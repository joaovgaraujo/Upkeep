use crate::advice::{self, Advice};
use crate::drivers::{self, DriverEntry};
use crate::engine::{self, AppEvent, Category, EngineExit, SkipFlags, Status, SummaryData};
use crate::i18n::{self, Lang, Strings};
use crate::optimize;
use crate::pins::{self, Manager, PinEntry};
use crate::reboot::{self, RebootFlags};
use crate::settings::{self, Settings};
use crate::system::{self, InstalledApp, ServiceEntry, StartupEntry, TaskEntry};
use crate::theme::{self, ThemeChoice};

use eframe::egui;
use std::collections::{HashMap, VecDeque};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{Receiver, Sender};
use std::sync::Arc;
use std::time::{Duration, Instant};

#[cfg(windows)]
use std::os::windows::process::CommandExt;

const MAX_LOG_LINES: usize = 10_000;

/// Shown in the bottom status bar. Deliberately not translated: a name and a
/// URL read the same in both languages.
const AUTHOR: &str = "joaovguedes";
const REPO_URL: &str = "https://github.com/joaovgaraujo/Upkeep";

/// Top-level pages, ordered by how often a non-technical user needs them.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Page {
    Update,
    Install,
    NewPc,
    Optimize,
    System,
    Tools,
    Advanced,
}

/// Sub-tabs inside the Advanced page (the old power-user surface).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Tab {
    Log,
    Summary,
    Pins,
    DriverStore,
}

/// Items a "Turn off all safe-to-turn-off" click would turn off.
enum BulkOff {
    Startup(Vec<StartupEntry>),
    Tasks(Vec<TaskEntry>),
}

/// The sections of the Startup & Services page.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum SystemSection {
    Startup,
    Tasks,
    Services,
}

/// Sortable columns shared by the Startup / Tasks / Services tables (each
/// table uses the subset that applies to it).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum SortField {
    Status,
    Advice,
    Name,
    Display,
    Time,
    StartMode,
}

/// Current sort of one table: which column, and which direction.
#[derive(Debug, Clone, Copy)]
struct TableSort {
    field: SortField,
    asc: bool,
}

impl TableSort {
    /// Default: enabled/running items first, alphabetical inside groups.
    fn on_first() -> Self {
        TableSort {
            field: SortField::Status,
            asc: true,
        }
    }

    /// Header click: same column flips direction, new column selects it
    /// (Time starts descending — the slow items are what you look for).
    fn click(&mut self, field: SortField) {
        if self.field == field {
            self.asc = !self.asc;
        } else {
            self.field = field;
            self.asc = field != SortField::Time;
        }
    }

    fn arrow(&self, field: SortField) -> &'static str {
        if self.field != field {
            ""
        } else if self.asc {
            " \u{25B2}"
        } else {
            " \u{25BC}"
        }
    }
}

pub struct DashboardApp {
    root: Option<PathBuf>,
    bat_path: Option<PathBuf>,
    settings: Settings,
    lang: Lang,
    theme_choice: ThemeChoice,
    ui_scale: f32,

    tx: Sender<AppEvent>,
    rx: Receiver<AppEvent>,

    cat_windows_update: bool,
    cat_feature_update: bool,
    cat_store: bool,
    cat_apps: bool,
    cat_steam: bool,
    /// Install a newer NVIDIA driver at the end of the run. Off by default.
    cat_nvidia: bool,
    /// Upkeep's own update: started, and what the last attempt failed with.
    self_updating: bool,
    self_update_error: Option<String>,
    self_update_ready: Option<crate::self_update::Prepared>,

    status: HashMap<Category, Status>,

    is_running: bool,
    run_start: Option<Instant>,
    last_output: Option<Instant>,

    // Run progress (0-100): elapsed time against the time the run probably
    // still needs, from earlier runs' phase lengths (crate::progress).
    progress: f32,
    tracker: Option<crate::progress::Tracker>,

    // Bundle chooser (preset app list with per-app selection)
    bundle_preset: Option<String>,
    bundle_apps: Vec<BundleApp>,
    /// Install page search text; filters the catalog by name, description or id.
    install_query: String,
    /// The chosen pack's optional apps (presets/<pack>.optional.json):
    /// shown unticked above the catalog.
    bundle_optional: Vec<String>,

    log_lines: VecDeque<String>,
    update_items: Vec<crate::updates::UpdateItem>,
    updates_loading: bool,
    updates_checked: bool,
    updates_error: Option<String>,
    /// Claude Code / Codex CLI installs found by the last update check.
    ai_cli_tools: Vec<crate::updates::AiCliTool>,
    /// Agent skills with a known source, found by the last update check.
    agent_skills: Vec<crate::updates::AgentSkill>,
    selected_update_ids: Option<Vec<String>>,
    update_plan: Option<crate::updates::UpdatePlan>,
    run_other_apps: bool,
    upkeep_check_started: bool,
    upkeep_check_loading: bool,
    upkeep_release: Option<Result<Option<crate::self_update::ReleaseCheck>, String>>,

    summary: Option<SummaryData>,
    engine_exit: Option<EngineExit>,
    toast_sent: bool,

    reboot: RebootFlags,
    show_reboot_confirm: bool,
    /// Set when the window was asked to close mid-run; the close is held
    /// until the user confirms, because closing tree-kills the update.
    show_close_confirm: bool,
    close_confirmed: bool,

    page: Page,
    active_tab: Tab,
    /// Developer screenshot run (UPKEEP_CAPTURE); None normally.
    capture: Option<crate::capture::Capture>,

    pins: Vec<PinEntry>,
    new_pin_id: String,
    new_pin_manager: Manager,
    pin_error: Option<String>,
    pin_save_msg: Option<String>,

    drivers: Vec<DriverEntry>,
    drivers_loading: bool,
    drivers_error: Option<String>,

    nvclean_help_open: bool,

    // New PC page: which setup phases run.
    newpc_restore: bool,
    newpc_sac_off: bool,
    newpc_tweaks: bool,
    newpc_toggles: bool,
    newpc_drivers: bool,
    /// NVIDIA graphics driver only; skipped on PCs without an NVIDIA card.
    newpc_nvidia: bool,
    newpc_oosu: bool,
    newpc_apps: bool,
    /// Run the full update after setup (Setup-NewPC.ps1 Phase 7).
    newpc_update: bool,

    // Optimize page: parallel selection flags for optimize::TWEAKS/TOGGLES.
    opt_tweaks: Vec<bool>,
    opt_toggles: Vec<bool>,
    opt_oosu: bool,
    /// OOSU mode shared by both pages: true = silent recommended config,
    /// false = open the program for a manual pick.
    opt_oosu_auto: bool,

    // Pin picker: installed packages detected via winget/choco.
    installed_apps: Vec<InstalledApp>,
    installed_loading: bool,
    pin_filter: String,

    // Startup & Services page (lazy-loaded on first open).
    system_section: SystemSection,
    services: Vec<ServiceEntry>,
    services_loading: bool,
    services_fetched: bool,
    services_error: Option<String>,
    services_filter: String,
    /// A Set-Service change in flight (service name), disabling the combos.
    service_busy: Option<String>,
    autostart_entries: Vec<StartupEntry>,
    autostart_loading: bool,
    autostart_fetched: bool,
    autostart_error: Option<String>,
    autostart_filter: String,
    autostart_sort: TableSort,
    /// A startup toggle in flight (entry name), disabling the buttons.
    autostart_busy: Option<String>,
    tasks_sort: TableSort,
    services_sort: TableSort,
    /// Advanced mode: also show the items marked "keep" (and, for services,
    /// the unidentified ones) that are best left alone.
    system_show_advanced: bool,
    /// Measured per-item startup times (boot-times.json), name -> seconds.
    boot_times: std::collections::HashMap<String, f64>,
    tasks: Vec<TaskEntry>,
    tasks_loading: bool,
    tasks_fetched: bool,
    tasks_error: Option<String>,
    tasks_filter: String,
    /// A scheduled-task toggle in flight (task name).
    tasks_busy: Option<String>,
    /// What was turned off on this page, kept off after app updates
    /// (choices.rs; re-applied by steps\Restore-StartupChoices.ps1).
    startup_choices: crate::choices::Choices,
    /// "Turn off all safe-to-turn-off" waiting for confirmation.
    bulk_off: Option<BulkOff>,

    /// Discovered preset packs: (slug, app count).
    presets: Vec<(String, usize)>,

    /// Set to true to ask the running engine to stop. `None` when idle.
    engine_stop: Option<Arc<AtomicBool>>,
    /// Set by the engine thread once it has fully finished, so window
    /// close can wait a bounded time instead of orphaning the run.
    engine_finished: Option<Arc<AtomicBool>>,

    last_error: Option<String>,
    startup_error: Option<String>,
    /// The notification area icon (`crate::monitor`) starts with Windows.
    monitor_on: bool,
}

impl DashboardApp {
    pub fn new(cc: &eframe::CreationContext<'_>) -> Self {
        theme::apply(&cc.egui_ctx);

        let mut app = Self::from_root(&cc.egui_ctx, settings::resolve_root());
        app.capture = crate::capture::Capture::from_env();
        if app.capture.is_some() {
            // Not saved: the capture run must leave the user's settings alone.
            if let Some(code) = crate::capture::Capture::theme() {
                theme::set_choice(&cc.egui_ctx, theme::ThemeChoice::from_code(&code));
            }
        } else {
            crate::monitor::resume(&app.settings.language);
        }
        app
    }

    fn from_root(ctx: &egui::Context, root: Option<PathBuf>) -> Self {
        let bat_path = root.as_ref().map(|r| r.join(settings::BAT_NAME));
        let mut settings = root
            .as_ref()
            .map(|r| settings::load_settings(r))
            .unwrap_or_default();
        // Heal an out-of-range hand-edited "UiScale" before the save below,
        // so it isn't re-emitted verbatim by this and every later save.
        settings.ui_scale = theme::clamp_scale(settings.ui_scale);
        // Persist so the settings file always exists with the current
        // (possibly autodiscovered) defaults, matching the PS dashboard.
        if let Some(r) = &root {
            let _ = settings::save_settings(r, &settings);
        }

        if let Some(bat) = &bat_path {
            pins::restore_saved(bat);
        }
        let pins = bat_path
            .as_ref()
            .and_then(|p| std::fs::read_to_string(p).ok())
            .map(|text| pins::parse_pins(&text))
            .unwrap_or_default();

        let presets = root
            .as_ref()
            .map(|r| discover_presets(&r.join("presets")))
            .unwrap_or_default();

        // The full catalog is visible from the start (nothing pre-checked);
        // pack cards only change the initial checkmarks. A missing/broken
        // apps.json degrades to an empty list and is reported on the page.
        let bundle_apps = root
            .as_ref()
            .and_then(|r| load_bundle(r, None).ok())
            .unwrap_or_default();

        let mut status = HashMap::new();
        for cat in [
            Category::WindowsUpdate,
            Category::FeatureUpdate,
            Category::Store,
            Category::Apps,
            Category::Steam,
            Category::Drivers,
        ] {
            status.insert(cat, Status::Idle);
        }

        let (tx, rx) = std::sync::mpsc::channel();

        let boot_times = root
            .as_ref()
            .map(|r| system::load_boot_times(r))
            .unwrap_or_default();

        let lang = i18n::resolve_language(&settings.language);
        let theme_choice = ThemeChoice::from_code(&settings.theme);
        theme::set_choice(ctx, theme_choice);
        let ui_scale = settings.ui_scale;
        theme::set_scale(ctx, ui_scale);

        let startup_error = if root.is_none() {
            Some(i18n::startup_error(lang, settings::BAT_NAME))
        } else {
            None
        };

        Self {
            root,
            bat_path,
            settings,
            lang,
            theme_choice,
            ui_scale,
            tx,
            rx,
            // Both need administrator rights, which user mode never asks for.
            cat_windows_update: !crate::USER_MODE,
            cat_feature_update: feature_update_offered(),
            cat_store: true,
            cat_apps: true,
            cat_steam: true,
            cat_nvidia: false,
            self_updating: false,
            self_update_error: crate::self_update::last_failure(),
            self_update_ready: None,
            status,
            is_running: false,
            run_start: None,
            last_output: None,
            progress: 0.0,
            tracker: None,
            bundle_preset: None,
            bundle_apps,
            install_query: String::new(),
            bundle_optional: Vec::new(),
            log_lines: VecDeque::new(),
            update_items: Vec::new(),
            updates_loading: false,
            updates_checked: false,
            updates_error: None,
            ai_cli_tools: Vec::new(),
            agent_skills: Vec::new(),
            selected_update_ids: None,
            update_plan: None,
            run_other_apps: true,
            upkeep_check_started: false,
            upkeep_check_loading: false,
            upkeep_release: None,
            summary: None,
            engine_exit: None,
            toast_sent: false,
            reboot: reboot::check_pending_reboot(),
            show_reboot_confirm: false,
            show_close_confirm: false,
            close_confirmed: false,
            page: Page::Update,
            capture: None,
            active_tab: Tab::Log,
            pins,
            new_pin_id: String::new(),
            new_pin_manager: Manager::Winget,
            pin_error: None,
            pin_save_msg: None,
            drivers: Vec::new(),
            drivers_loading: false,
            drivers_error: None,
            nvclean_help_open: false,
            newpc_restore: true,
            newpc_sac_off: false,
            newpc_tweaks: true,
            newpc_toggles: true,
            newpc_drivers: false,
            newpc_nvidia: true,
            newpc_oosu: false,
            newpc_apps: true,
            newpc_update: true,
            opt_tweaks: optimize::TWEAKS.iter().map(|t| t.default_on).collect(),
            opt_toggles: optimize::TOGGLES.iter().map(|t| t.default_on).collect(),
            opt_oosu: false,
            opt_oosu_auto: true,
            installed_apps: Vec::new(),
            installed_loading: false,
            pin_filter: String::new(),
            system_section: SystemSection::Startup,
            services: Vec::new(),
            services_loading: false,
            services_fetched: false,
            services_error: None,
            services_filter: String::new(),
            service_busy: None,
            autostart_entries: Vec::new(),
            autostart_loading: false,
            autostart_fetched: false,
            autostart_error: None,
            autostart_filter: String::new(),
            autostart_sort: TableSort::on_first(),
            autostart_busy: None,
            tasks_sort: TableSort::on_first(),
            services_sort: TableSort::on_first(),
            system_show_advanced: false,
            boot_times,
            tasks: Vec::new(),
            tasks_loading: false,
            tasks_fetched: false,
            tasks_error: None,
            tasks_filter: String::new(),
            tasks_busy: None,
            startup_choices: crate::choices::Choices::default_path()
                .map(|p| crate::choices::Choices::load(&p))
                .unwrap_or_default(),
            bulk_off: None,
            presets,
            engine_stop: None,
            engine_finished: None,
            last_error: None,
            startup_error,
            monitor_on: crate::monitor::is_on(),
        }
    }

    fn tr(&self) -> &'static Strings {
        i18n::tr(self.lang)
    }

    fn set_language(&mut self, preference: &str) {
        self.settings.language = preference.to_string();
        self.lang = i18n::resolve_language(preference);
        if self.root.is_none() {
            self.startup_error = Some(i18n::startup_error(self.lang, settings::BAT_NAME));
        }
        if let Some(root) = &self.root {
            let _ = settings::save_settings(root, &self.settings);
        }
        crate::monitor::language_changed(preference);
    }

    fn draw_monitor_switch(&mut self, ui: &mut egui::Ui) {
        // Not there in a source checkout before it is built.
        if crate::monitor::program().is_none() {
            return;
        }
        let t = self.tr();
        let mut on = self.monitor_on;
        if ui
            .checkbox(&mut on, t.monitor_label)
            .on_hover_text(t.monitor_hint)
            .changed()
            && self.capture.is_none()
        {
            match crate::monitor::set(on, &self.settings.language) {
                Ok(()) => self.monitor_on = on,
                Err(e) => self.push_error(format!("Update monitor: {e}")),
            }
        }
    }

    fn set_ui_scale(&mut self, ctx: &egui::Context, scale: f32) {
        // Persistence is left to `track_ui_scale`, which sees this change on
        // the next pass exactly as it sees a keyboard zoom.
        theme::set_scale(ctx, theme::clamp_scale(scale));
    }

    /// Mirror egui's zoom factor into `ui_scale` and settings.json.
    ///
    /// egui handles Ctrl+Plus / Ctrl+Minus / Ctrl+0 itself, changing the zoom
    /// behind the app's back. Without this the Text size combo would keep
    /// displaying a stale percentage, and re-picking the value it *thinks* is
    /// current would be a no-op the user can't escape.
    fn track_ui_scale(&mut self, ctx: &egui::Context) {
        let zoom = ctx.zoom_factor();
        if (self.ui_scale - zoom).abs() < f32::EPSILON {
            return;
        }
        // egui's Ctrl+Plus goes up to 5.0, well past what we support. Pull it
        // back into range rather than persisting a value the next launch
        // would silently snap away from.
        let clamped = theme::clamp_scale(zoom);
        if (clamped - zoom).abs() >= f32::EPSILON {
            theme::set_scale(ctx, clamped);
        }
        let zoom = clamped;
        self.ui_scale = zoom;
        self.settings.ui_scale = zoom;
        if let Some(root) = &self.root {
            let _ = settings::save_settings(root, &self.settings);
        }
    }

    fn set_theme(&mut self, ctx: &egui::Context, choice: ThemeChoice) {
        if self.theme_choice == choice {
            return;
        }
        self.theme_choice = choice;
        self.settings.theme = choice.code().to_string();
        theme::set_choice(ctx, choice);
        if let Some(root) = &self.root {
            let _ = settings::save_settings(root, &self.settings);
        }
    }

    fn push_error(&mut self, msg: impl Into<String>) {
        let msg = msg.into();
        self.push_log(format!("[error] {msg}"));
        self.last_error = Some(msg);
    }

    fn push_log(&mut self, line: String) {
        self.log_lines.push_back(line);
        while self.log_lines.len() > MAX_LOG_LINES {
            self.log_lines.pop_front();
        }
    }

    fn drain_events(&mut self) {
        while let Ok(event) = self.rx.try_recv() {
            match event {
                AppEvent::LogLine(line) => {
                    self.advance_progress(&line);
                    self.push_log(line);
                    self.last_output = Some(Instant::now());
                }
                AppEvent::CategoryStatus(cat, status) => {
                    self.status.insert(cat, status);
                }
                AppEvent::Summary(summary) => {
                    // Defensively ignore a summary with every field `None`:
                    // it can't flip any category chip meaningfully, and
                    // treating it as "a summary was received" would corrupt
                    // the end-of-run finalization/status-label logic below.
                    if !summary.is_empty() {
                        self.summary = Some(*summary);
                        // Real summary = the run's work is done; only the
                        // bat's trailing countdown remains.
                        self.progress = self.progress.max(99.0);
                        if let Some(t) = self.tracker.as_mut() {
                            t.summary_seen();
                        }
                    }
                }
                AppEvent::EngineExited(exit) => {
                    self.is_running = false;
                    // The run is over; nothing left to stop or wait on.
                    self.engine_stop = None;
                    self.engine_finished = None;
                    self.engine_exit = Some(exit);
                    // Only fill the bar if the engine actually got far enough
                    // to produce a summary. A spawn failure exiting instantly
                    // used to draw a full 100% bar above the red "engine
                    // produced no summary" banner.
                    if self.summary.is_some() {
                        self.progress = 100.0;
                        if let Some(t) = self.tracker.as_mut() {
                            t.finish();
                        }
                    }
                    self.finalize_categories();
                    self.send_toast();
                    crate::monitor::check_again();
                }
                AppEvent::RebootStatus(flags) => {
                    self.reboot = flags;
                }
                AppEvent::DriverList(result) => {
                    self.drivers_loading = false;
                    match result {
                        Ok(list) => {
                            self.drivers = list;
                            self.drivers_error = None;
                        }
                        Err(e) => self.drivers_error = Some(e),
                    }
                }
                AppEvent::SelfUpdateReady(Ok(ready)) => self.self_update_ready = Some(ready),
                AppEvent::SelfUpdateReady(Err(error)) => {
                    self.self_updating = false;
                    self.self_update_error = Some(error);
                }
                AppEvent::UpkeepRelease(result) => {
                    self.upkeep_check_loading = false;
                    self.upkeep_release = Some(result);
                }
                AppEvent::UpdateInventory(result) => {
                    if let Some(plan) = self.update_plan.as_mut().filter(|p| p.loading) {
                        plan.loading = false;
                        match &result {
                            Ok(items) => {
                                plan.items = items.clone();
                                if let Some(ids) = &plan.only_ids {
                                    plan.items.retain(|item| ids.contains(&item.id));
                                }
                                for item in &mut plan.items {
                                    item.selected = true;
                                }
                                plan.error = None;
                            }
                            Err(error) => plan.error = Some(error.clone()),
                        }
                    }
                    self.updates_loading = false;
                    self.updates_checked = true;
                    match result {
                        Ok(items) => {
                            self.update_items = items;
                            self.updates_error = None;
                        }
                        Err(e) => {
                            self.update_items.clear();
                            self.updates_error = Some(e);
                        }
                    }
                }
                AppEvent::AiCliChannels(result) => {
                    // A failed detection only hides the choice; updates still run.
                    self.ai_cli_tools = result.unwrap_or_default();
                    if let Some(plan) = self.update_plan.as_mut() {
                        if plan.ai_cli.is_empty() {
                            plan.ai_cli = self.ai_cli_tools.clone();
                        }
                    }
                }
                AppEvent::AgentSkills(result) => {
                    self.agent_skills = result.unwrap_or_default();
                    if let Some(plan) = self.update_plan.as_mut() {
                        if plan.skills.is_empty() {
                            plan.skills = self.agent_skills.clone();
                        }
                    }
                }
                AppEvent::InstalledApps(list) => {
                    self.installed_apps = list;
                    self.installed_loading = false;
                }
                AppEvent::ServiceList(result) => {
                    self.services_loading = false;
                    self.service_busy = None;
                    match result {
                        Ok(list) => {
                            self.services = list;
                            self.reload_startup_choices();
                            self.services_error = None;
                        }
                        Err(e) => self.services_error = Some(e),
                    }
                }
                AppEvent::StartupList(result) => {
                    self.autostart_loading = false;
                    self.autostart_busy = None;
                    match result {
                        Ok(list) => {
                            self.autostart_entries = list;
                            self.reload_startup_choices();
                            self.autostart_error = None;
                        }
                        Err(e) => self.autostart_error = Some(e),
                    }
                }
                AppEvent::TaskList(result) => {
                    self.tasks_loading = false;
                    self.tasks_busy = None;
                    match result {
                        Ok(list) => {
                            self.tasks = list;
                            self.reload_startup_choices();
                            self.tasks_error = None;
                        }
                        Err(e) => self.tasks_error = Some(e),
                    }
                }
                AppEvent::Error(msg) => {
                    // Deliberately NOT attributed to the driver query any
                    // more: `AppEvent::Error` is the generic channel, so an
                    // unrelated failure (a startup toggle, a service change)
                    // arriving while the Driver Store tab happened to be
                    // loading was shown as a driver error and cleared that
                    // tab's spinner. Driver failures report through
                    // `DriverList(Err(..))`.
                    self.push_error(msg);
                }
            }
        }
    }

    /// Called on `AppEvent::EngineExited`. Resolves every checked category's
    /// final status from the parsed summary (if any), then makes sure no
    /// category is left dangling in `Idle`/`Running` -- which would
    /// otherwise happen for a category whose `[tag]` marker fired (flipping
    /// it to `Running`) but that never got a matching summary field, e.g.
    /// because the engine was killed mid-category or died before producing
    /// a summary at all.
    fn finalize_categories(&mut self) {
        let summary_received = self.summary.is_some();

        if let Some(summary) = &self.summary {
            if self.cat_windows_update {
                if let Some(v) = &summary.windows_update {
                    self.status.insert(
                        Category::WindowsUpdate,
                        if summary_value_is_benign(v) {
                            Status::Ok
                        } else {
                            Status::Error
                        },
                    );
                }
            }
            if self.cat_feature_update {
                if let Some(v) = &summary.feature_update {
                    self.status.insert(
                        Category::FeatureUpdate,
                        if summary_value_is_benign(v) {
                            Status::Ok
                        } else {
                            Status::Error
                        },
                    );
                }
            }
            if self.cat_apps {
                let present: Vec<&String> = [
                    &summary.winget,
                    &summary.topgrade,
                    &summary.ea_app,
                    &summary.jdownloader,
                    &summary.ai_clis,
                    &summary.agent_skills,
                    &summary.ghub,
                    &summary.rustdesk,
                    &summary.nvidia,
                ]
                .into_iter()
                .flatten()
                .collect();
                if !present.is_empty() {
                    let bad = present.iter().any(|v| !summary_value_is_benign(v));
                    self.status
                        .insert(Category::Apps, if bad { Status::Error } else { Status::Ok });
                }
            }
            if self.cat_steam {
                if let Some(v) = &summary.steam {
                    self.status.insert(
                        Category::Steam,
                        if summary_value_is_benign(v) {
                            Status::Ok
                        } else {
                            Status::Error
                        },
                    );
                }
            }
            if self.cat_store {
                if let Some(v) = &summary.store {
                    self.status.insert(
                        Category::Store,
                        if summary_value_is_benign(v) {
                            Status::Ok
                        } else {
                            Status::Error
                        },
                    );
                }
            }
        }

        // Any checked category still unresolved (never touched above,
        // whether it's sitting at `Idle` because it never started, or at
        // `Running` because it started but the engine ended before a
        // matching summary field arrived) needs a final status now.
        //
        // Exit code -1 after a real summary was parsed is the *expected*
        // end of every run (the watchdog kills the bat's trailing
        // `timeout /t 60`), so it counts as a clean exit here just like 0.
        let exit_ok = matches!(self.engine_exit, Some(EngineExit::Code(0)))
            || (summary_received && matches!(self.engine_exit, Some(EngineExit::Stopped)));
        let checks = [
            (self.cat_windows_update, Category::WindowsUpdate),
            (self.cat_feature_update, Category::FeatureUpdate),
            (self.cat_store, Category::Store),
            (self.cat_apps, Category::Apps),
            (self.cat_steam, Category::Steam),
        ];
        for (checked, cat) in checks {
            if !checked {
                // An unchecked category still gets a chip drawn for it, and
                // it can have been knocked off "Skipped" mid-run: several
                // Apps-mapped tags ([setup], [pins], [discord], [ea], [run])
                // are emitted unconditionally by the engine, with no
                // knowledge of the skip flags, which flipped Apps to
                // "Running" and left it stuck there. Pin it back to Skipped.
                self.status.insert(cat, Status::Skipped);
                continue;
            }
            let unresolved = matches!(
                self.status.get(&cat).copied().unwrap_or(Status::Idle),
                Status::Idle | Status::Running
            );
            if unresolved {
                let resolved = if !summary_received {
                    // The engine died (or was killed) before ever producing
                    // a summary: we have no evidence this category
                    // succeeded, so treat it as an error rather than idle.
                    Status::Error
                } else if exit_ok {
                    Status::Ok
                } else {
                    Status::Error
                };
                self.status.insert(cat, resolved);
            }
        }
    }

    fn send_toast(&mut self) {
        if self.toast_sent {
            return;
        }
        self.toast_sent = true;

        let t = self.tr();
        let cats: [(bool, &str, Category); 5] = [
            (
                self.cat_windows_update,
                t.cat_windows_update,
                Category::WindowsUpdate,
            ),
            (
                self.cat_feature_update,
                t.toast_cat_feature_update,
                Category::FeatureUpdate,
            ),
            (self.cat_store, t.toast_cat_store, Category::Store),
            (self.cat_apps, t.toast_cat_apps, Category::Apps),
            (self.cat_steam, t.toast_cat_steam, Category::Steam),
        ];

        let mut all_ok = true;
        let mut lines = Vec::new();
        for (checked, label, cat) in cats {
            if !checked {
                continue;
            }
            let status = self.status.get(&cat).copied().unwrap_or(Status::Idle);
            if status == Status::Error {
                all_ok = false;
            }
            lines.push(format!("{label}: {}", status_label(t, status)));
        }

        if lines.is_empty() {
            return;
        }

        let title = if all_ok {
            t.toast_title_ok
        } else {
            t.toast_title_issues
        };
        let body = lines.join("\n");

        if let Err(e) = notify_rust::Notification::new()
            .summary(title)
            .body(&body)
            .show()
        {
            self.push_error(format!("Toast notification failed: {e}"));
        }
    }

    /// Asks a running engine to stop. Idempotent: safe to call twice, and
    /// safe when nothing is running.
    ///
    /// This only raises a flag. The engine thread notices within one poll of
    /// its 150 ms loop, then kills the process tree and reports
    /// `EngineExit::Stopped` through the normal channel, so the UI settles
    /// exactly as it does for any other end-of-run.
    fn request_stop(&mut self) {
        if let Some(stop) = &self.engine_stop {
            stop.store(true, Ordering::Relaxed);
        }
    }

    /// Blocks (briefly) until the engine thread confirms it has finished.
    ///
    /// Called from `on_exit`, where the alternative is leaving `cmd.exe`,
    /// topgrade, winget and any half-finished installer running headless
    /// with no window and no log.
    ///
    /// The race this has to survive: when the flag is set, the engine thread
    /// is almost certainly parked in `line_rx.recv_timeout(150ms)`, so it
    /// cannot see the flag for up to 150 ms. It then runs `kill_tree` (one
    /// `taskkill` call) and `wait_bounded` (<= KILL_GRACE). That bounds the
    /// real wait at roughly 150 ms + 2 s, so the cap below is generous.
    /// Nothing is joined -- a `JoinHandle::join()` has no timeout and could
    /// hang the close forever, which is precisely the failure being fixed.
    /// If the cap does expire we return anyway: `kill_tree` has already been
    /// issued, so the process tree is dead even if the thread hasn't yet
    /// tidied up. Any `EngineExited` it sends afterwards goes to a dropped
    /// receiver and is discarded by the existing `let _ = tx.send(..)`.
    fn wait_for_engine_stop(&mut self, cap: Duration) {
        let Some(finished) = self.engine_finished.take() else {
            return;
        };
        let deadline = Instant::now() + cap;
        while !finished.load(Ordering::Acquire) && Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(25));
        }
    }

    fn start_run(&mut self, ctx: &egui::Context, confirmed: bool) {
        // The window closes after the last screenshot and would end the run.
        if self.capture.is_some() {
            return;
        }
        if self.self_updating {
            self.push_error("Upkeep is updating itself. Run the updates when it opens again.");
            return;
        }
        self.reboot = reboot::check_pending_reboot();
        if self.reboot.requires_reboot() && !confirmed {
            self.show_reboot_confirm = true;
            return;
        }
        self.show_reboot_confirm = false;

        let invoke_engine = self.cat_windows_update
            || self.cat_feature_update
            || self.cat_store
            || self.cat_apps
            || self.cat_steam
            || self.cat_nvidia;

        self.status.insert(
            Category::WindowsUpdate,
            if self.cat_windows_update {
                Status::Idle
            } else {
                Status::Skipped
            },
        );
        self.status.insert(
            Category::FeatureUpdate,
            if self.cat_feature_update {
                Status::Idle
            } else {
                Status::Skipped
            },
        );
        self.status.insert(
            Category::Store,
            if self.cat_store {
                Status::Idle
            } else {
                Status::Skipped
            },
        );
        self.status.insert(
            Category::Apps,
            if self.cat_apps {
                Status::Idle
            } else {
                Status::Skipped
            },
        );
        self.status.insert(
            Category::Steam,
            if self.cat_steam {
                Status::Idle
            } else {
                Status::Skipped
            },
        );
        self.summary = None;
        self.engine_exit = None;
        self.toast_sent = false;
        self.last_error = None;

        // Build the progress model from the checked categories and the
        // phase lengths of the last completed runs.
        let history = std::env::var_os("USERPROFILE")
            .map(|p| {
                crate::progress::History::load(
                    &Path::new(&p).join("Documents").join("SystemUpdateLogs"),
                    5,
                )
            })
            .unwrap_or_default();
        self.tracker = Some(crate::progress::Tracker::new(
            &history,
            self.cat_windows_update,
            self.cat_feature_update,
            self.cat_store,
            self.cat_apps,
            self.cat_steam,
        ));
        self.progress = 0.0;

        if invoke_engine {
            self.log_lines.clear();
            self.is_running = true;
            self.run_start = Some(Instant::now());
            self.last_output = Some(Instant::now());

            let skip = SkipFlags {
                selected_only: self.selected_update_ids.is_some()
                    && !self.run_other_apps
                    && !self.cat_windows_update
                    && !self.cat_feature_update
                    && !self.cat_store
                    && !self.cat_steam
                    && !self.cat_nvidia
                    // The short path only runs winget, not the switch.
                    && !self.ai_cli_tools.iter().any(|tool| tool.switch_pending()),
                install_nvidia: self.cat_nvidia,
                skip_other_apps: !self.run_other_apps,
                selected_ids: self.selected_update_ids.take(),
                skip_winupdate: !self.cat_windows_update,
                skip_feature_update: !self.cat_feature_update,
                skip_store: !self.cat_store,
                skip_apps: !self.cat_apps,
                skip_steam: !(self.cat_steam),
            };

            if let (Some(bat), Some(root)) = (self.bat_path.clone(), self.root.clone()) {
                let stop = Arc::new(AtomicBool::new(false));
                let finished = Arc::new(AtomicBool::new(false));
                self.engine_stop = Some(Arc::clone(&stop));
                self.engine_finished = Some(Arc::clone(&finished));
                engine::spawn_engine(
                    bat,
                    root,
                    skip,
                    self.tx.clone(),
                    ctx.clone(),
                    stop,
                    finished,
                );
            } else {
                self.push_error("Engine path not resolved; cannot start run.");
                self.is_running = false;
            }
        }
    }

    /// Feeds an engine output line to the progress model.
    fn advance_progress(&mut self, line: &str) {
        let now = self.run_start.map_or(0.0, |s| s.elapsed().as_secs_f32());
        if let Some(t) = self.tracker.as_mut() {
            t.on_line(line, now);
        }
    }

    fn resolve_sdio_exe(&self) -> Option<PathBuf> {
        let dir = &self.settings.sdio_path;
        if dir.is_empty() {
            return None;
        }
        let p = Path::new(dir);
        if p.extension().is_some_and(|e| e.eq_ignore_ascii_case("exe")) && p.is_file() {
            return Some(p.to_path_buf());
        }
        if !p.is_dir() {
            return None;
        }
        let entries: Vec<PathBuf> = std::fs::read_dir(p)
            .ok()?
            .flatten()
            .map(|e| e.path())
            .filter(|path| {
                path.extension()
                    .is_some_and(|e| e.eq_ignore_ascii_case("exe"))
                    && path
                        .file_name()
                        .and_then(|n| n.to_str())
                        .is_some_and(|n| n.to_uppercase().starts_with("SDIO"))
            })
            .collect();
        // Prefer the lexicographically-newest x64 build, then any build.
        let is_x64 = |p: &&PathBuf| {
            p.file_name()
                .and_then(|n| n.to_str())
                .is_some_and(|n| n.to_uppercase().contains("X64"))
        };
        entries
            .iter()
            .filter(is_x64)
            .max()
            .or_else(|| entries.iter().max())
            .cloned()
    }

    /// Opens SDIO's GUI, offering to install it via winget when it is absent.
    ///
    /// Deliberately opens the GUI rather than running `-autoinstall`. Swapping
    /// GPU/chipset/storage drivers is the most destructive thing this tool can
    /// do, so the user should see what will change before it changes; SDIO's
    /// own author points people at its scripting engine rather than the
    /// unattended switches, and the first run downloads driver packs measured
    /// in gigabytes over BitTorrent. `Setup-NewPC.ps1` keeps the unattended
    /// path, where a restore point has just been taken.
    ///
    /// No arguments, and `spawn_detached` sets the working directory to the
    /// exe's own folder -- required, because sdio.cfg refers to `drivers` and
    /// `indexes` by RELATIVE path.
    fn launch_sdio(&mut self) {
        // Re-run autodiscovery first so an SDIO installed a moment ago is
        // found without restarting the dashboard (the RAPR button already
        // does this; this one used to dead-end instead).
        if self.resolve_sdio_exe().is_none() {
            if let Some(root) = &self.root {
                self.settings = settings::load_settings(root);
            }
        }
        match self.resolve_sdio_exe() {
            Some(exe) => {
                let mut cmd = Command::new(&exe);
                if let Some(dir) = exe.parent() {
                    cmd.current_dir(dir);
                }
                match cmd.spawn() {
                    Ok(child) => self.repair_usb4_after(child),
                    Err(e) => self.push_error(format!("Failed to launch SDIO: {e}")),
                }
            }
            None => {
                // Don't dead-end on "edit settings.json" -- offer the install.
                // winget is the right source: HTTPS *and* a pinned hash, which
                // a bare download URL does not give you.
                let mut cmd = Command::new("cmd");
                cmd.args([
                    "/c",
                    "winget install --id GlennDelahoy.SnappyDriverInstallerOrigin -e --accept-package-agreements --accept-source-agreements && pause",
                ]);
                #[cfg(windows)]
                cmd.creation_flags(engine::CREATE_NEW_CONSOLE);
                match cmd.spawn() {
                    Ok(_) => self.push_log(
                        "[drivers] SDIO not found - installing via winget; try the button again once it finishes.".to_string(),
                    ),
                    Err(e) => self.push_error(format!("winget launch failed: {e}")),
                }
            }
        }
    }

    /// Once SDIO exits, runs Repair-Usb4Driver.ps1 in the background. SDIO
    /// offers Intel's standalone Thunderbolt driver for USB4 controllers that
    /// must use the Windows inbox driver, and installing it kills the port;
    /// the script is a no-op on machines where that did not happen. Output
    /// goes to Logs\usb4-repair.log (this runs detached from the UI).
    fn repair_usb4_after(&self, mut sdio: std::process::Child) {
        let Some(root) = self.root.clone() else {
            return;
        };
        let script = root.join("Repair-Usb4Driver.ps1");
        if !script.is_file() {
            return;
        }
        std::thread::spawn(move || {
            let _ = sdio.wait();
            let logs = root.join("Logs");
            let _ = std::fs::create_dir_all(&logs);
            let Ok(log) = std::fs::File::create(logs.join("usb4-repair.log")) else {
                return;
            };
            let mut cmd = Command::new("powershell.exe");
            cmd.args(["-NoProfile", "-ExecutionPolicy", "Bypass", "-File"]);
            cmd.arg(&script);
            if let Ok(err_log) = log.try_clone() {
                cmd.stderr(err_log);
            }
            cmd.stdout(log);
            #[cfg(windows)]
            cmd.creation_flags(engine::CREATE_NO_WINDOW);
            let _ = cmd.status();
        });
    }

    fn refresh_drivers(&mut self, ctx: &egui::Context) {
        self.drivers_loading = true;
        self.drivers_error = None;
        let tx = self.tx.clone();
        let ctx = ctx.clone();
        let lang = self.lang;
        let timeout = Duration::from_secs(self.settings.driver_query_timeout_sec.max(1));
        std::thread::spawn(move || {
            let result = match drivers::run_pnputil(timeout) {
                Ok(text) => Ok(drivers::parse_pnputil_output(&text)),
                Err(drivers::PnpUtilError::TimedOut) => {
                    Err(i18n::tr(lang).drivers_query_timeout.to_string())
                }
                Err(drivers::PnpUtilError::Failed(code)) => Err(i18n::pnputil_failed(lang, code)),
                Err(drivers::PnpUtilError::Io(e)) => Err(format!("Failed to run pnputil: {e}")),
            };
            let _ = tx.send(AppEvent::DriverList(result));
            ctx.request_repaint();
        });
    }

    fn refresh_installed(&mut self, ctx: &egui::Context) {
        if self.installed_loading {
            return;
        }
        self.installed_loading = true;
        let tx = self.tx.clone();
        let ctx = ctx.clone();
        std::thread::spawn(move || {
            let apps = system::query_installed(Duration::from_secs(90));
            let _ = tx.send(AppEvent::InstalledApps(apps));
            ctx.request_repaint();
        });
    }

    fn refresh_services(&mut self, ctx: &egui::Context) {
        if self.services_loading {
            return;
        }
        self.services_loading = true;
        self.services_fetched = true;
        self.services_error = None;
        let tx = self.tx.clone();
        let ctx = ctx.clone();
        std::thread::spawn(move || {
            let result = system::query_services(Duration::from_secs(60));
            let _ = tx.send(AppEvent::ServiceList(result));
            ctx.request_repaint();
        });
    }

    fn refresh_startup(&mut self, ctx: &egui::Context) {
        if self.autostart_loading {
            return;
        }
        self.autostart_loading = true;
        self.autostart_fetched = true;
        self.autostart_error = None;
        let tx = self.tx.clone();
        let ctx = ctx.clone();
        std::thread::spawn(move || {
            let result = system::query_startup(Duration::from_secs(60));
            let _ = tx.send(AppEvent::StartupList(result));
            ctx.request_repaint();
        });
    }

    fn refresh_tasks(&mut self, ctx: &egui::Context) {
        if self.tasks_loading {
            return;
        }
        self.tasks_loading = true;
        self.tasks_fetched = true;
        self.tasks_error = None;
        let tx = self.tx.clone();
        let ctx = ctx.clone();
        std::thread::spawn(move || {
            let result = system::query_tasks(Duration::from_secs(90));
            let _ = tx.send(AppEvent::TaskList(result));
            ctx.request_repaint();
        });
    }

    fn save_pins(&mut self) {
        let t = self.tr();
        if let Some(bat) = &self.bat_path {
            match pins::write_pins(bat, &self.pins) {
                Ok(()) => {
                    pins::save_copy(&self.pins);
                    self.pin_save_msg = Some(t.pins_saved_msg.to_string());
                    self.pin_error = None;
                }
                Err(e) => {
                    self.pin_error = Some(format!("{} {e}", t.pins_save_failed_prefix));
                }
            }
        }
    }
}

/// One selectable app inside the bundle-chooser dialog.
#[derive(Debug, Clone)]
struct BundleApp {
    slug: String,
    name: String,
    category: String,
    description: String,
    /// Portuguese description (apps.json `description_pt`); empty = fall
    /// back to the English one.
    description_pt: String,
    winget: String,
    choco: String,
    selected: bool,
}

impl BundleApp {
    fn description_for(&self, lang: Lang) -> &str {
        if lang == Lang::PtBr && !self.description_pt.is_empty() {
            &self.description_pt
        } else {
            &self.description
        }
    }
}

/// Loads the full apps.json catalog, sorted by category then name. With a
/// `preset`, that pack's slug list decides which entries start pre-checked;
/// with `None`, everything starts unchecked.
fn load_bundle(root: &Path, preset: Option<&str>) -> Result<Vec<BundleApp>, String> {
    let catalog_text =
        std::fs::read_to_string(root.join("apps.json")).map_err(|e| format!("apps.json: {e}"))?;
    let catalog: serde_json::Value =
        serde_json::from_str(&catalog_text).map_err(|e| format!("apps.json: {e}"))?;

    let default_slugs: Vec<String> = match preset {
        Some(preset) => {
            let preset_path = root.join("presets").join(format!("{preset}.json"));
            let preset_text =
                std::fs::read_to_string(&preset_path).map_err(|e| format!("{preset}.json: {e}"))?;
            serde_json::from_str(&preset_text).map_err(|e| format!("{preset}.json: {e}"))?
        }
        None => Vec::new(),
    };
    let defaults: std::collections::HashSet<&str> = default_slugs
        .iter()
        .map(std::string::String::as_str)
        .collect();

    let obj = catalog
        .as_object()
        .ok_or_else(|| "apps.json: expected a JSON object".to_string())?;

    let mut out = Vec::with_capacity(obj.len());
    for (slug, entry) in obj {
        let field = |key: &str| -> String {
            entry
                .get(key)
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string()
        };
        let name = {
            let n = field("content");
            if n.is_empty() {
                slug.clone()
            } else {
                n
            }
        };
        out.push(BundleApp {
            name,
            category: field("category"),
            description: field("description"),
            description_pt: field("description_pt"),
            winget: field("winget"),
            choco: field("choco"),
            selected: defaults.contains(slug.as_str()),
            slug: slug.clone(),
        });
    }
    out.sort_by(|a, b| {
        a.category
            .cmp(&b.category)
            .then_with(|| a.name.to_lowercase().cmp(&b.name.to_lowercase()))
    });
    Ok(out)
}

/// A pack's optional extras from presets/<pack>.optional.json. These are
/// offered unticked in the GUI; Install-Apps.ps1 -Preset never reads them.
fn load_optional(root: &Path, preset: &str) -> Vec<String> {
    std::fs::read_to_string(root.join("presets").join(format!("{preset}.optional.json")))
        .ok()
        .and_then(|text| serde_json::from_str(&text).ok())
        .unwrap_or_default()
}

fn discover_presets(dir: &Path) -> Vec<(String, usize)> {
    let mut out = Vec::new();
    if let Ok(entries) = std::fs::read_dir(dir) {
        for e in entries.flatten() {
            let path = e.path();
            if path
                .extension()
                .is_some_and(|e| e.eq_ignore_ascii_case("json"))
            {
                if let Some(stem) = path.file_stem().and_then(|s| s.to_str()) {
                    // winutil-*.json are tweak configs, not app packs, and
                    // <pack>.optional.json lists a pack's unticked extras.
                    if stem.starts_with("winutil") || stem.ends_with(".optional") {
                        continue;
                    }
                    let count = std::fs::read_to_string(&path)
                        .ok()
                        .and_then(|text| serde_json::from_str::<Vec<String>>(&text).ok())
                        .map_or(0, |slugs| slugs.len());
                    out.push((stem.to_string(), count));
                }
            }
        }
    }
    // Show the curated packs in a friendly order: basic, dev, full, then rest.
    let rank = |slug: &str| match slug {
        "new-pc-basic" => 0,
        "dev-machine" => 1,
        "full" => 2,
        _ => 3,
    };
    out.sort_by(|a, b| rank(&a.0).cmp(&rank(&b.0)).then_with(|| a.0.cmp(&b.0)));
    out
}

/// Clickable column header that drives a TableSort (click = sort by this
/// column, click again = reverse).
fn sort_header(ui: &mut egui::Ui, label: &str, field: SortField, sort: &mut TableSort) {
    let text = egui::RichText::new(format!("{label}{}", sort.arrow(field))).strong();
    if ui.add(egui::Button::new(text).frame(false)).clicked() {
        sort.click(field);
    }
}

/// Ranks an advice for sorting: safe-to-disable first, unknown last.
fn advice_sort_rank(entry: Option<&'static advice::AdviceEntry>) -> u8 {
    match entry.map(|e| e.advice) {
        Some(Advice::SafeOff) => 0,
        Some(Advice::Optional) => 1,
        Some(Advice::Keep) => 2,
        None => 3,
    }
}

/// Compares two optional measured times, keeping unmeasured rows together.
fn cmp_time(a: Option<f64>, b: Option<f64>) -> std::cmp::Ordering {
    match (a, b) {
        (Some(x), Some(y)) => x.partial_cmp(&y).unwrap_or(std::cmp::Ordering::Equal),
        (Some(_), None) => std::cmp::Ordering::Greater,
        (None, Some(_)) => std::cmp::Ordering::Less,
        (None, None) => std::cmp::Ordering::Equal,
    }
}

/// Right-aligned "3.9 s" cell for a measured startup time (blank if none).
fn time_cell(ui: &mut egui::Ui, secs: Option<f64>) {
    if let Some(secs) = secs {
        let color = if secs >= 3.0 {
            theme::warn_amber()
        } else {
            theme::subtle_text()
        };
        ui.label(
            egui::RichText::new(format!("{secs:.1} s"))
                .small()
                .color(color),
        );
    }
}

/// Colored advice badge ("keep" / "your choice" / "safe to turn off") with
/// the curated note as hover text. Draws a subtle dash for unknown items.
fn advice_badge(
    ui: &mut egui::Ui,
    t: &Strings,
    lang: Lang,
    entry: Option<&'static advice::AdviceEntry>,
) {
    match entry {
        Some(e) => {
            let (label, color) = match e.advice {
                Advice::Keep => (t.advice_keep, theme::status_ok()),
                // Amber is kept for real risk; an optional item is the user's call.
                Advice::Optional => (t.advice_optional, theme::subtle_text()),
                Advice::SafeOff => (t.advice_safeoff, theme::text_strong()),
            };
            ui.label(egui::RichText::new(label).small().color(color))
                .on_hover_text(e.note(lang));
        }
        None => {
            ui.label(
                egui::RichText::new("\u{2014}")
                    .small()
                    .color(theme::status_idle()),
            );
        }
    }
}

/// Opens a Windows shell target (an .msc console, an ms-settings: URI, ...)
/// detached and without flashing a console window.
fn open_windows_target(target: &str) {
    let mut cmd = Command::new("cmd");
    cmd.args(["/c", "start", "", target]);
    #[cfg(windows)]
    cmd.creation_flags(0x0800_0000); // CREATE_NO_WINDOW
    let _ = cmd.spawn();
}

/// The one-click "Update now" button; true when clicked.
fn draw_self_update_button(ui: &mut egui::Ui, pt: bool, updating: bool, running: bool) -> bool {
    if updating {
        ui.spinner();
        ui.label(if pt {
            "Baixando. O Upkeep fecha e abre de novo sozinho."
        } else {
            "Downloading. Upkeep closes and opens again by itself."
        });
        return false;
    }
    ui.add_enabled(
        !running,
        egui::Button::new(
            egui::RichText::new(if pt { "Atualizar agora" } else { "Update now" })
                .color(theme::on_accent()),
        )
        .fill(theme::accent_green()),
    )
    .on_disabled_hover_text(if pt {
        "Disponível quando a execução terminar."
    } else {
        "Available when the run ends."
    })
    .clicked()
}

fn spawn_detached(path: &Path, args: &[&str]) -> std::io::Result<()> {
    let mut cmd = Command::new(path);
    cmd.args(args);
    if let Some(dir) = path.parent() {
        cmd.current_dir(dir);
    }
    cmd.spawn().map(|_| ())
}

fn status_label(t: &Strings, status: Status) -> &'static str {
    match status {
        Status::Idle => t.status_chip_idle,
        Status::Running => t.status_chip_running,
        Status::Ok => t.status_chip_ok,
        Status::Error => t.status_chip_error,
        Status::Skipped => t.status_chip_skipped,
    }
}

fn status_color(status: Status) -> egui::Color32 {
    match status {
        Status::Idle => theme::status_idle(),
        Status::Running => theme::status_running(),
        Status::Ok => theme::status_ok(),
        Status::Error => theme::status_error(),
        Status::Skipped => theme::status_skipped(),
    }
}

impl eframe::App for DashboardApp {
    fn update(&mut self, ctx: &egui::Context, _frame: &mut eframe::Frame) {
        self.draw(ctx);
    }

    fn on_exit(&mut self, _gl: Option<&eframe::glow::Context>) {
        if self.is_running {
            self.request_stop();
            self.wait_for_engine_stop(Duration::from_secs(5));
        }
    }
}

impl DashboardApp {
    fn draw(&mut self, ctx: &egui::Context) {
        // Point the palette accessors at whichever theme egui is painting
        // with this frame -- it can change under us when the OS flips
        // light/dark while we're running.
        if self.capture.is_none() {
            theme::follow_system(ctx, self.theme_choice);
        }
        theme::sync(ctx);
        self.track_ui_scale(ctx);
        self.drain_events();
        self.apply_self_update(ctx);
        if !self.upkeep_check_started && self.root.is_some() {
            self.check_upkeep_release(ctx);
        }

        if self.is_running {
            ctx.request_repaint_after(Duration::from_millis(250));
            // Time moves the bar: elapsed against the expected remainder.
            let now = self.run_start.map_or(0.0, |s| s.elapsed().as_secs_f32());
            if let Some(t) = self.tracker.as_mut() {
                self.progress = self.progress.max(t.fraction(now) * 100.0);
            }
        }

        self.show_capture_page();
        self.draw_top_banner(ctx);
        self.draw_bottom_status(ctx);

        egui::CentralPanel::default().show(ctx, |ui| {
            match self.page {
                // Advanced and System host their own virtualized scroll
                // areas (log, tables) - nesting those inside another
                // ScrollArea breaks stick-to-bottom and row virtualization.
                Page::Advanced | Page::System => {
                    let min_width = if self.page == Page::System {
                        940.0
                    } else {
                        780.0
                    };
                    egui::ScrollArea::horizontal()
                        .id_salt("wide_data_pages")
                        .auto_shrink([false, false])
                        .show(ui, |ui| {
                            ui.set_min_width(min_width);
                            if self.page == Page::System {
                                self.draw_system_page(ui, ctx);
                            } else {
                                self.draw_advanced_page(ui, ctx);
                            }
                        });
                }
                page => {
                    egui::ScrollArea::vertical()
                        .auto_shrink([false, false])
                        .show(ui, |ui| match page {
                            Page::Update => self.draw_update_page(ui, ctx),
                            Page::Install => self.draw_install_page(ui),
                            Page::NewPc => self.draw_newpc_page(ui),
                            Page::Optimize => self.draw_optimize_page(ui),
                            _ => self.draw_tools_page(ui),
                        });
                }
            }
        });

        self.intercept_close(ctx);
        self.draw_close_dialog(ctx);
        self.draw_reboot_dialog(ctx);
        self.draw_update_confirmation(ctx);
        self.draw_nvclean_help(ctx);

        if let Some(c) = self.capture.as_mut() {
            if c.step(ctx) {
                ctx.send_viewport_cmd(egui::ViewportCommand::Close);
            }
        }
    }

    /// In a capture run, open the page the next screenshot is of.
    fn show_capture_page(&mut self) {
        let Some(name) = self.capture.as_ref().and_then(|c| c.current()) else {
            return;
        };
        let (page, section, tab) = match name {
            "install" => (Page::Install, None, None),
            "newpc" => (Page::NewPc, None, None),
            "optimize" => (Page::Optimize, None, None),
            "startup" => (Page::System, Some(SystemSection::Startup), None),
            "tasks" => (Page::System, Some(SystemSection::Tasks), None),
            "services" => (Page::System, Some(SystemSection::Services), None),
            "tools" => (Page::Tools, None, None),
            "log" => (Page::Advanced, None, Some(Tab::Log)),
            "summary" => (Page::Advanced, None, Some(Tab::Summary)),
            "pins" => (Page::Advanced, None, Some(Tab::Pins)),
            "drivers" => (Page::Advanced, None, Some(Tab::DriverStore)),
            _ => (Page::Update, None, None),
        };
        self.page = page;
        if let Some(s) = section {
            self.system_section = s;
        }
        if let Some(t) = tab {
            self.active_tab = t;
        }
    }
}

/// Lays out `add` inside a horizontally centered column, so pages read like a
/// document instead of hugging the left edge of a maximized window.
///
/// `preferred_w` is the target width on an ordinary window (and the floor
/// below which the column never shrinks further than available space). On a
/// much wider window -- a large monitor, or several thousand pixels on an
/// ultrawide/4K setup -- staying pinned at `preferred_w` wastes most of the
/// window and forces far more vertical scrolling than the content needs, so
/// the column grows past it, capped at `MAX_W` so prose doesn't turn into
/// unreadably long lines.
fn centered_column(ui: &mut egui::Ui, preferred_w: f32, add: impl FnOnce(&mut egui::Ui)) {
    const MAX_W: f32 = 1500.0;
    let available = ui.available_width();
    let target = (available * 0.65).clamp(preferred_w, MAX_W);
    let w = available.min(target);
    let pad = ((available - w) / 2.0).max(0.0);
    ui.horizontal(|ui| {
        let spacing = ui.spacing().item_spacing.x;
        ui.spacing_mut().item_spacing.x = 0.0;
        ui.add_space(pad);
        ui.allocate_ui_with_layout(
            egui::vec2(w, 0.0),
            egui::Layout::top_down(egui::Align::Min),
            |ui| {
                ui.spacing_mut().item_spacing.x = spacing;
                ui.set_width(w);
                ui.style_mut().wrap_mode = Some(egui::TextWrapMode::Wrap);
                add(ui);
            },
        );
    });
}

impl DashboardApp {
    fn check_upkeep_release(&mut self, ctx: &egui::Context) {
        if self.upkeep_check_loading {
            return;
        }
        self.upkeep_check_started = true;
        self.upkeep_check_loading = true;
        self.upkeep_release = None;
        let tx = self.tx.clone();
        let ctx = ctx.clone();
        std::thread::spawn(move || {
            let result = crate::self_update::check();
            let _ = tx.send(AppEvent::UpkeepRelease(result));
            ctx.request_repaint();
        });
    }

    fn draw_upkeep_release(&mut self, ui: &mut egui::Ui, ctx: &egui::Context) {
        let pt = self.lang == Lang::PtBr;
        let mut start_update = None;
        ui.set_max_width((ctx.screen_rect().width() - 32.0).clamp(160.0, 360.0));
        ui.style_mut().wrap_mode = Some(egui::TextWrapMode::Wrap);
        ui.strong(format!("Upkeep {}", env!("CARGO_PKG_VERSION")));
        ui.label(if pt {
            "Verifica releases estáveis no GitHub ao abrir o Upkeep."
        } else {
            "Checks stable GitHub releases when Upkeep opens."
        });
        if self.upkeep_check_loading {
            ui.horizontal(|ui| {
                ui.spinner();
                ui.label(if pt {
                    "Consultando GitHub..."
                } else {
                    "Checking GitHub..."
                });
            });
        } else if let Some(result) = &self.upkeep_release {
            match result {
                Ok(Some(release)) => match release.relation {
                    std::cmp::Ordering::Greater => {
                        ui.colored_label(
                            theme::accent_green(),
                            if pt {
                                format!("Nova versão disponível: {}", release.version)
                            } else {
                                format!("New version available: {}", release.version)
                            },
                        );
                        start_update =
                            draw_self_update_button(ui, pt, self.self_updating, self.is_running)
                                .then(|| release.version.clone());
                        ui.hyperlink_to(
                            if pt { "Ver novidades" } else { "What's new" },
                            &release.url,
                        );
                    }
                    std::cmp::Ordering::Equal => {
                        ui.label(if pt {
                            "Você está na versão mais recente."
                        } else {
                            "You have the latest release."
                        });
                    }
                    std::cmp::Ordering::Less => {
                        ui.label(if pt {
                            format!(
                                "Esta instalação é mais recente que a release publicada ({}).",
                                release.version
                            )
                        } else {
                            format!(
                                "This installation is newer than the published release ({}).",
                                release.version
                            )
                        });
                    }
                },
                Ok(None) => {
                    ui.label(if pt {
                        "Nenhuma release estável publicada."
                    } else {
                        "No stable release has been published."
                    });
                }
                Err(error) => {
                    ui.colored_label(
                        theme::warn_amber(),
                        if pt {
                            "Não foi possível verificar. Confira a conexão e tente novamente."
                        } else {
                            "Could not check. Check your connection and try again."
                        },
                    );
                    ui.collapsing(if pt { "Detalhes" } else { "Details" }, |ui| {
                        ui.label(error);
                    });
                }
            }
        }
        if ui
            .add_enabled(
                !self.upkeep_check_loading,
                egui::Button::new(if pt {
                    "Verificar versão do Upkeep"
                } else {
                    "Check for Upkeep updates"
                }),
            )
            .clicked()
        {
            self.check_upkeep_release(ctx);
        }
        ui.hyperlink_to(
            if pt {
                "Todas as releases"
            } else {
                "All releases"
            },
            crate::self_update::RELEASES_URL,
        );
        if let Some(version) = start_update {
            self.start_self_update(version, ctx);
        }
    }

    /// Downloads and checks the new version in the background; the window
    /// closes only once the file is ready (AppEvent::SelfUpdateReady).
    fn start_self_update(&mut self, version: String, ctx: &egui::Context) {
        let Some(root) = self.root.clone() else {
            return;
        };
        if self.self_updating || self.is_running {
            return;
        }
        self.self_updating = true;
        self.self_update_error = None;
        let tx = self.tx.clone();
        let ctx = ctx.clone();
        std::thread::spawn(move || {
            let result = crate::self_update::prepare(&root, &version);
            let _ = tx.send(AppEvent::SelfUpdateReady(result));
            ctx.request_repaint();
        });
    }

    /// Starts the installer step and closes the window for it. Not while a
    /// run is going: its files would be replaced under it.
    fn apply_self_update(&mut self, ctx: &egui::Context) {
        let Some(ready) = self.self_update_ready.take() else {
            return;
        };
        let result = match &self.root {
            _ if self.is_running => {
                Err("An update run started meanwhile. Try again when it ends.".to_string())
            }
            Some(root) => crate::self_update::apply(root, &ready),
            None => Err("Upkeep's folder was not found.".to_string()),
        };
        match result {
            Ok(()) => ctx.send_viewport_cmd(egui::ViewportCommand::Close),
            Err(error) => {
                crate::self_update::discard(&ready);
                self.self_updating = false;
                self.self_update_error = Some(error);
            }
        }
    }

    fn draw_top_banner(&mut self, ctx: &egui::Context) {
        let t = self.tr();
        let mut selected_lang: Option<&str> = None;
        let mut selected_theme: Option<ThemeChoice> = None;
        let mut selected_scale: Option<f32> = None;
        let mut start_update: Option<String> = None;

        let header = egui::Frame::new()
            .fill(theme::header_bg())
            .inner_margin(egui::Margin::symmetric(16, 4));
        egui::TopBottomPanel::top("top_banner")
            .frame(header)
            .show(ctx, |ui| {
                let narrow = ui.available_width() < 720.0;
                ui.horizontal(|ui| {
                    // One bar: the mark and name, the page tabs, then settings
                    // and About as icons at the right edge.
                    let (mark, _) =
                        ui.allocate_exact_size(egui::vec2(20.0, 20.0), egui::Sense::hover());
                    ui.painter().circle_stroke(
                        mark.center(),
                        7.5,
                        egui::Stroke::new(2.4_f32, theme::accent_green()),
                    );
                    ui.label(
                        egui::RichText::new(t.app_heading)
                            .font(theme::semibold(19.0))
                            .color(theme::text_strong()),
                    );
                    ui.add_space(18.0);
                    // Too narrow for tabs beside the name: they get their
                    // own row below (a dropdown if still too narrow).
                    if !narrow {
                        let nav_w = ui.available_width() - 100.0;
                        ui.allocate_ui_with_layout(
                            egui::vec2(nav_w, 44.0),
                            egui::Layout::left_to_right(egui::Align::Center),
                            |ui| self.draw_nav_tabs(ui),
                        );
                    }
                    // Push the two icons to the right edge.
                    ui.add_space((ui.available_width() - 96.0).max(0.0));
                    let icon = |glyph: &str| {
                        egui::RichText::new(glyph)
                            .size(19.0)
                            .color(theme::subtle_text())
                    };
                    ui.menu_button(icon("\u{2699}"), |ui| {
                        egui::ScrollArea::vertical()
                            .max_height((ctx.screen_rect().height() - 70.0).max(80.0))
                            .show(ui, |ui| {
                                ui.style_mut().wrap_mode = Some(egui::TextWrapMode::Wrap);
                                ui.set_max_width(
                                    (ctx.screen_rect().width() - 32.0).clamp(160.0, 320.0),
                                );
                                ui.label(t.language_label);
                                let language_name = |code: &str| match code {
                                    "en" => t.language_en,
                                    "pt-BR" => t.language_pt_br,
                                    _ => t.language_system,
                                };
                                egui::ComboBox::from_id_salt("language")
                                    .selected_text(language_name(&self.settings.language))
                                    .show_ui(ui, |ui| {
                                        for code in ["system", "en", "pt-BR"] {
                                            if ui
                                                .selectable_label(
                                                    self.settings.language == code,
                                                    language_name(code),
                                                )
                                                .clicked()
                                            {
                                                selected_lang = Some(code);
                                            }
                                        }
                                    });
                                ui.separator();
                                ui.label(t.text_size_label);
                                let pct = |s: f32| format!("{}%", (s * 100.0).round() as i32);
                                egui::ComboBox::from_id_salt("text_size")
                                    .selected_text(pct(self.ui_scale))
                                    .show_ui(ui, |ui| {
                                        for scale in theme::UI_SCALES {
                                            if ui
                                                .selectable_label(
                                                    (self.ui_scale - scale).abs() < f32::EPSILON,
                                                    pct(scale),
                                                )
                                                .clicked()
                                            {
                                                selected_scale = Some(scale);
                                            }
                                        }
                                    });
                                if ui.button(t.reset_text_size).clicked() {
                                    selected_scale = Some(theme::windows_text_scale());
                                }
                                ui.separator();
                                ui.label(t.theme_label);
                                let theme_name = |c: ThemeChoice| match c {
                                    ThemeChoice::System => t.theme_system,
                                    ThemeChoice::Light => t.theme_light,
                                    ThemeChoice::Dark => t.theme_dark,
                                };
                                egui::ComboBox::from_id_salt("theme")
                                    .selected_text(theme_name(self.theme_choice))
                                    .show_ui(ui, |ui| {
                                        for choice in [
                                            ThemeChoice::System,
                                            ThemeChoice::Light,
                                            ThemeChoice::Dark,
                                        ] {
                                            if ui
                                                .selectable_label(
                                                    self.theme_choice == choice,
                                                    theme_name(choice),
                                                )
                                                .clicked()
                                            {
                                                selected_theme = Some(choice);
                                            }
                                        }
                                    });
                                ui.separator();
                                self.draw_monitor_switch(ui);
                            });
                    })
                    .response
                    .on_hover_text(t.appearance_label);
                    let about = if self.lang == Lang::PtBr {
                        "Sobre"
                    } else {
                        "About"
                    };
                    ui.menu_button(icon("\u{2139}"), |ui| {
                        egui::ScrollArea::vertical()
                            .max_height((ctx.screen_rect().height() - 70.0).max(80.0))
                            .show(ui, |ui| self.draw_upkeep_release(ui, ctx));
                    })
                    .response
                    .on_hover_text(about);
                });
                if narrow {
                    ui.horizontal_wrapped(|ui| self.draw_nav_tabs(ui));
                }
                if let Some(Ok(Some(release))) = &self.upkeep_release {
                    if release.relation == std::cmp::Ordering::Greater {
                        ui.horizontal_wrapped(|ui| {
                            ui.colored_label(
                                theme::accent_green(),
                                if self.lang == Lang::PtBr {
                                    format!("Upkeep {} disponível", release.version)
                                } else {
                                    format!("Upkeep {} available", release.version)
                                },
                            );
                            start_update = draw_self_update_button(
                                ui,
                                self.lang == Lang::PtBr,
                                self.self_updating,
                                self.is_running,
                            )
                            .then(|| release.version.clone());
                            ui.hyperlink_to(
                                if self.lang == Lang::PtBr {
                                    "Novidades"
                                } else {
                                    "What's new"
                                },
                                &release.url,
                            );
                        });
                    }
                }
                if let Some(error) = &self.self_update_error {
                    ui.colored_label(
                        theme::warn_amber(),
                        if self.lang == Lang::PtBr {
                            format!("O Upkeep não foi atualizado: {error}")
                        } else {
                            format!("Upkeep was not updated: {error}")
                        },
                    );
                }
                if let Some(version) = start_update {
                    self.start_self_update(version, ctx);
                }
                if let Some(err) = &self.startup_error {
                    egui::Frame::new()
                        .fill(theme::banner_warn_bg())
                        .inner_margin(egui::Margin::same(8))
                        .show(ui, |ui| {
                            ui.colored_label(theme::warn_amber(), format!("⚠ {err}"));
                        });
                    ui.add_space(4.0);
                }

                if self.reboot.requires_reboot() {
                    egui::Frame::new()
                        .fill(theme::banner_caution_bg())
                        .inner_margin(egui::Margin::same(8))
                        .show(ui, |ui| {
                            ui.horizontal_wrapped(|ui| {
                                ui.colored_label(theme::warn_amber(), t.reboot_detected_prefix);
                                if self.reboot.cbs {
                                    ui.colored_label(theme::warn_amber(), t.reboot_cbs);
                                }
                                if self.reboot.windows_update {
                                    ui.colored_label(theme::warn_amber(), t.reboot_windows_update);
                                }
                                if self.reboot.pending_file_rename {
                                    ui.colored_label(
                                        theme::warn_amber(),
                                        t.reboot_pending_file_rename,
                                    );
                                }
                            });
                        });
                    ui.add_space(4.0);
                }
                ui.add_space(2.0);
            });

        if let Some(lang) = selected_lang {
            self.set_language(lang);
        }
        if let Some(choice) = selected_theme {
            self.set_theme(ctx, choice);
        }
        if let Some(scale) = selected_scale {
            self.set_ui_scale(ctx, scale);
        }
    }

    /// Page tabs inside the header bar: the things a user comes here to do,
    /// plus Advanced for the power-user surfaces. Falls back to a dropdown
    /// when the window is too narrow for all of them.
    fn draw_nav_tabs(&mut self, ui: &mut egui::Ui) {
        let t = self.tr();
        {
            // Installing apps, new-PC setup, tweaks and services all need
            // administrator rights; the portable build leaves those pages out.
            let pages: Vec<(Page, &str)> = [
                (Page::Update, t.nav_update),
                (Page::Install, t.nav_install),
                (Page::NewPc, t.nav_newpc),
                (Page::Optimize, t.nav_optimize),
                (Page::System, t.nav_system),
                (Page::Tools, t.nav_tools),
                (Page::Advanced, t.nav_advanced),
            ]
            .into_iter()
            .filter(|(page, _)| {
                !crate::USER_MODE
                    || !matches!(
                        page,
                        Page::Install | Page::NewPc | Page::Optimize | Page::System
                    )
            })
            .collect();
            // A link elsewhere may point at a page this build leaves out.
            if !pages.iter().any(|(page, _)| *page == self.page) {
                self.page = Page::Update;
            }
            let needed: f32 = pages
                .iter()
                .map(|(_, label)| {
                    ui.painter()
                        .layout_no_wrap(
                            (*label).to_string(),
                            egui::FontId::proportional(16.0),
                            egui::Color32::WHITE,
                        )
                        .size()
                        .x
                        + 2.0 * ui.spacing().button_padding.x
                        + 2.0 * ui.spacing().item_spacing.x
                        + 4.0
                })
                .sum();
            if needed > ui.available_width() {
                ui.horizontal_wrapped(|ui| {
                    ui.label(t.navigation_label);
                    let current = pages.iter().find(|(page, _)| *page == self.page).unwrap().1;
                    egui::ComboBox::from_id_salt("compact_navigation")
                        .selected_text(current)
                        .width(ui.available_width().min(240.0))
                        .show_ui(ui, |ui| {
                            for (page, label) in pages {
                                ui.selectable_value(&mut self.page, page, label);
                            }
                        });
                });
            } else {
                for (page, label) in pages {
                    if tab_button(ui, self.page == page, label, 16.0).clicked() {
                        self.page = page;
                    }
                }
            }
        }
    }

    fn check_updates(&mut self, ctx: &egui::Context) {
        if self.updates_loading || self.is_running {
            return;
        }
        let Some(root) = self.root.clone() else {
            return;
        };
        self.updates_loading = true;
        self.updates_error = None;
        let tx = self.tx.clone();
        let ctx = ctx.clone();
        {
            let (root, tx, ctx) = (root.clone(), tx.clone(), ctx.clone());
            std::thread::spawn(move || {
                let result = crate::updates::ai_cli_channels(&root);
                let _ = tx.send(AppEvent::AiCliChannels(result));
                ctx.request_repaint();
            });
        }
        {
            let (root, tx, ctx) = (root.clone(), tx.clone(), ctx.clone());
            std::thread::spawn(move || {
                let result = crate::updates::agent_skills(&root);
                let _ = tx.send(AppEvent::AgentSkills(result));
                ctx.request_repaint();
            });
        }
        std::thread::spawn(move || {
            let result = crate::updates::inventory(&root);
            let _ = tx.send(AppEvent::UpdateInventory(result));
            ctx.request_repaint();
        });
    }

    fn draw_update_picker(&mut self, ui: &mut egui::Ui, ctx: &egui::Context) {
        let pt = self.lang == Lang::PtBr;
        if self.updates_loading {
            ui.horizontal(|ui| {
                ui.spinner();
                ui.label(if pt {
                    "Procurando novas versões dos seus apps..."
                } else {
                    "Looking for new versions of your apps..."
                });
            });
            return;
        }
        if let Some(error) = &self.updates_error {
            ui.colored_label(
                theme::warn_amber(),
                if pt {
                    "Não foi possível verificar as atualizações. Tente novamente."
                } else {
                    "Could not check for updates. Please try again."
                },
            );
            ui.collapsing(if pt { "Ver detalhes" } else { "Show details" }, |ui| {
                ui.label(error);
            });
            return;
        }
        if !self.updates_checked {
            return;
        }
        if self.update_items.is_empty() {
            ui.label(
                egui::RichText::new(if pt {
                    "Nenhuma atualização de app encontrada."
                } else {
                    "No app updates found."
                })
                .strong(),
            );
            ui.label(if pt {
                "Nenhum app pendente no WinGet. As categorias selecionadas abaixo ainda serão verificadas ao atualizar."
            } else {
                "No pending WinGet apps. The selected categories below will still be checked when updating."
            });
            return;
        }
        ui.label(
            egui::RichText::new(if pt {
                format!("Apps disponíveis: {}", self.update_items.len())
            } else {
                format!("Choose apps · {} available", self.update_items.len())
            })
            .size(20.0)
            .strong(),
        );
        ui.label(if pt {
            "Marque os apps que deseja atualizar. Você revisará a lista antes de começar."
        } else {
            "Check the apps you want to update. You will review the list before anything starts."
        });
        ui.add_space(6.0);
        ui.horizontal_wrapped(|ui| {
            if ui
                .small_button(if pt { "Selecionar todos" } else { "Select all" })
                .clicked()
            {
                for item in &mut self.update_items {
                    item.selected = true;
                }
            }
            if ui
                .small_button(if pt {
                    "Limpar seleção"
                } else {
                    "Clear selection"
                })
                .clicked()
            {
                for item in &mut self.update_items {
                    item.selected = false;
                }
            }
        });
        let mut ignore = None;
        ui.style_mut().spacing.scroll = egui::style::ScrollStyle::solid();
        egui::ScrollArea::vertical()
            .id_salt("update_picker")
            .scroll_bar_visibility(egui::scroll_area::ScrollBarVisibility::AlwaysVisible)
            .max_height(440.0)
            .min_scrolled_height(300.0)
            .auto_shrink([false, false])
            .show(ui, |ui| {
                for item in &mut self.update_items {
                    ui.push_id(&item.id, |ui| {
                        ui.separator();
                        ui.checkbox(
                            &mut item.selected,
                            egui::RichText::new(&item.name).size(17.0).strong(),
                        )
                        .on_hover_text(&item.id);
                        ui.horizontal_wrapped(|ui| {
                            ui.label(
                                egui::RichText::new(if pt {
                                    format!(
                                        "Instalada: {}   Nova: {}",
                                        item.current, item.available
                                    )
                                } else {
                                    format!("Installed: {}   New: {}", item.current, item.available)
                                })
                                .size(15.0),
                            );
                            ui.menu_button(if pt { "Opções" } else { "Options" }, |ui| {
                                if ui
                                    .button(if pt {
                                        "Ignorar este app"
                                    } else {
                                        "Ignore this app"
                                    })
                                    .clicked()
                                {
                                    ignore = Some(item.id.clone());
                                    ui.close();
                                }
                            });
                        });
                    });
                }
            });
        if let Some(id) = ignore {
            match crate::updates::load_ignored().and_then(|mut ignored| {
                if !ignored.contains(&id) {
                    ignored.push(id.clone());
                }
                crate::updates::save_ignored(&ignored)
            }) {
                Ok(()) => self.update_items.retain(|item| item.id != id),
                Err(error) => self.updates_error = Some(error),
            }
        }
        let _ = ctx;
    }

    fn draw_ignored_updates(&mut self, ui: &mut egui::Ui, ctx: &egui::Context) {
        let pt = self.lang == Lang::PtBr;
        match crate::updates::load_ignored() {
            Ok(mut ignored) => {
                if ignored.is_empty() {
                    ui.label(if pt {
                        "Nenhum app ignorado."
                    } else {
                        "No ignored apps."
                    });
                } else {
                    ui.label(if pt {
                        "Estes apps não entram na lista de atualizações do Upkeep."
                    } else {
                        "These apps are excluded from Upkeep's app update list."
                    });
                    let mut restore = None;
                    for id in &ignored {
                        ui.horizontal_wrapped(|ui| {
                            ui.label(id);
                            if ui
                                .small_button(if pt {
                                    "Voltar a verificar"
                                } else {
                                    "Check again"
                                })
                                .clicked()
                            {
                                restore = Some(id.clone());
                            }
                        });
                    }
                    if let Some(id) = restore {
                        ignored.retain(|item| item != &id);
                        match crate::updates::save_ignored(&ignored) {
                            Ok(()) => self.check_updates(ctx),
                            Err(error) => self.updates_error = Some(error),
                        }
                    }
                }
            }
            Err(error) => {
                ui.label(error);
            }
        }
    }

    fn draw_update_confirmation(&mut self, ctx: &egui::Context) {
        let Some(plan) = self.update_plan.as_mut() else {
            return;
        };
        if plan.ai_cli.is_empty() && !self.ai_cli_tools.is_empty() {
            plan.ai_cli = self.ai_cli_tools.clone();
        }
        if plan.skills.is_empty() && !self.agent_skills.is_empty() {
            plan.skills = self.agent_skills.clone();
        }
        let pt = self.lang == Lang::PtBr;
        let mut confirm = false;
        let mut cancel = false;
        let mut retry = false;
        let offered = *plan.review_categories.get_or_insert([
            plan.windows,
            plan.feature,
            plan.store,
            plan.steam,
            plan.other_apps,
            plan.nvidia,
        ]);
        let response = egui::Modal::new(egui::Id::new("confirm_updates")).show(ctx, |ui| {
            let screen = ctx.screen_rect();
            ui.style_mut().spacing.scroll = egui::style::ScrollStyle::solid();
            ui.set_width((screen.width() - 48.0).clamp(180.0, 760.0));
            ui.heading(if pt { "Confirmar atualizações" } else { "Confirm updates" });
            let count = plan.selected_ids().len();
            let categories = [plan.windows, plan.feature, plan.store, plan.steam, plan.other_apps, plan.nvidia]
                .into_iter().filter(|selected| *selected).count();
            ui.label(if pt {
                format!("{count} apps WinGet · {categories} categorias")
            } else {
                format!("{count} WinGet apps · {categories} categories")
            });
            ui.separator();
            // One scroll region, with a reserved viewport: a nested auto-sized
            // scroll area can collapse the app list to a single visible row.
            // Keep the confirmation actions outside the scrolling content.
            let content_height = (screen.height() - 180.0).clamp(48.0, 620.0);
            egui::ScrollArea::vertical()
                .id_salt("confirmation_items")
                .scroll_bar_visibility(egui::scroll_area::ScrollBarVisibility::AlwaysVisible)
                .max_height(content_height)
                .min_scrolled_height(content_height)
                .auto_shrink([false, false])
                .show(ui, |ui| {
                    ui.spacing_mut().item_spacing.y = 4.0;
                    if plan.loading {
                        ui.spinner();
                        ui.label(if pt { "Verificando atualizações antes de confirmar..." } else { "Checking available updates before confirmation..." });
                    }
                    if let Some(error) = &plan.error {
                        ui.colored_label(theme::status_error(), error);
                        retry = ui.button(if pt { "Verificar novamente" } else { "Check again" }).clicked();
                    }
                    ui.add_enabled_ui(!plan.loading && plan.error.is_none(), |ui| {
                        ui.strong(if pt { "Aplicativos WinGet" } else { "WinGet applications" });
                        if plan.items.is_empty() && !plan.loading && plan.error.is_none() {
                            ui.label(if pt { "Nenhuma atualização pendente no WinGet. As categorias abaixo continuam incluídas." } else { "No pending WinGet updates. The categories below are still included." });
                        }
                        if !plan.items.is_empty() {
                            ui.horizontal_wrapped(|ui| {
                                if ui.small_button(if pt { "Selecionar todos" } else { "Select all" }).clicked() {
                                    for item in &mut plan.items { item.selected = true; }
                                }
                                if ui.small_button(if pt { "Limpar seleção" } else { "Clear selection" }).clicked() {
                                    for item in &mut plan.items { item.selected = false; }
                                }
                            });
                        }
                        for item in &mut plan.items {
                            ui.push_id(&item.id, |ui| {
                                ui.separator();
                                ui.checkbox(&mut item.selected, egui::RichText::new(&item.name).size(17.0).strong())
                                    .on_hover_text(&item.id);
                                ui.horizontal_wrapped(|ui| {
                                    ui.label(if pt { format!("Instalada: {}", item.current) } else { format!("Installed: {}", item.current) });
                                    ui.label(egui::RichText::new(if pt { format!("Nova: {}", item.available) } else { format!("New: {}", item.available) }).color(theme::accent_green()));
                                });
                                ui.add_space(2.0);
                            });
                        }
                        if !plan.ai_cli.is_empty() {
                            ui.separator();
                            ui.strong("Claude Code / Codex CLI");
                            ui.label(if pt {
                                "Escolha por onde cada um é instalado e atualizado. Ao trocar, o Upkeep instala pelo novo método, confere, e só então remove o antigo."
                            } else {
                                "Choose how each one is installed and updated. When you switch, Upkeep installs through the new method, checks it, and only then removes the old one."
                            });
                        }
                        for tool in &mut plan.ai_cli {
                            ui.push_id(tool.key.clone(), |ui| {
                                ui.add_space(2.0);
                                let installed = tool
                                    .installs
                                    .iter()
                                    .map(|i| format!("{} {}", crate::updates::method_label(&i.method, pt), i.version))
                                    .collect::<Vec<_>>()
                                    .join(", ");
                                ui.horizontal_wrapped(|ui| {
                                    ui.label(egui::RichText::new(&tool.name).size(17.0).strong());
                                    ui.label(if pt { format!("Instalado: {installed}") } else { format!("Installed: {installed}") });
                                });
                                if let Some((method, version)) = tool.newer_method() {
                                    let label = crate::updates::method_label(&method, pt);
                                    ui.colored_label(theme::warn_amber(), if pt {
                                        format!("{label} já tem a versão {version}.")
                                    } else {
                                        format!("{label} already has version {version}.")
                                    });
                                }
                                ui.horizontal_wrapped(|ui| {
                                    ui.label(if pt { "Atualizar por:" } else { "Update with:" });
                                    let current = crate::updates::method_label(&tool.preferred, pt);
                                    egui::ComboBox::from_id_salt("ai_cli_method")
                                        .selected_text(current)
                                        .show_ui(ui, |ui| {
                                            ui.selectable_value(&mut tool.preferred, String::new(), crate::updates::method_label("", pt));
                                            for method in tool.targets.clone() {
                                                let text = match tool.latest.get(&method) {
                                                    Some(v) => format!("{} ({v})", crate::updates::method_label(&method, pt)),
                                                    None => crate::updates::method_label(&method, pt).to_string(),
                                                };
                                                ui.selectable_value(&mut tool.preferred, method, text);
                                            }
                                        });
                                });
                                if tool.switch_pending() {
                                    let new = crate::updates::method_label(&tool.preferred, pt);
                                    let old = tool
                                        .installs
                                        .iter()
                                        .filter(|i| i.method != tool.preferred)
                                        .map(|i| crate::updates::method_label(&i.method, pt))
                                        .collect::<Vec<_>>()
                                        .join(", ");
                                    ui.label(egui::RichText::new(if pt {
                                        format!("Esta execução troca {old} por {new}. A escolha fica salva para as próximas.")
                                    } else {
                                        format!("This run replaces {old} with {new}. The choice is saved for later runs.")
                                    }).color(theme::subtle_text()));
                                }
                            });
                        }
                        if !plan.skills.is_empty() {
                            ui.separator();
                            ui.strong(if pt { "Skills do Claude Code" } else { "Claude Code skills" });
                            ui.label(if pt {
                                "Marcadas: atualizadas de onde vieram. Desmarcadas: ficam como estão. A escolha fica salva."
                            } else {
                                "Checked: updated from where they came from. Unchecked: kept as they are. The choice is saved."
                            });
                            ui.horizontal_wrapped(|ui| {
                                if ui.small_button(if pt { "Atualizar todas" } else { "Update all" }).clicked() {
                                    for s in &mut plan.skills { s.keep = false; }
                                }
                                if ui.small_button(if pt { "Manter todas" } else { "Keep all" }).clicked() {
                                    for s in &mut plan.skills { s.keep = true; }
                                }
                            });
                            for skill in &mut plan.skills {
                                ui.push_id(("skill", skill.name.clone()), |ui| {
                                    let mut update = !skill.keep;
                                    ui.horizontal_wrapped(|ui| {
                                        if ui.checkbox(&mut update, egui::RichText::new(&skill.name).strong()).changed() {
                                            skill.keep = !update;
                                        }
                                        ui.label(egui::RichText::new(&skill.source).weak());
                                    });
                                });
                            }
                        }
                        if offered.iter().any(|value| *value) {
                            ui.separator();
                            ui.strong(if pt { "Serviços incluídos" } else { "Included services" });
                            ui.label(if pt { "Detectam e atualizam seus próprios itens após a confirmação." } else { "Detect and update their own items after confirmation." });
                        }
                        if offered[0] { ui.checkbox(&mut plan.windows, "Windows Update"); }
                        if offered[1] {
                            ui.checkbox(&mut plan.feature, if pt { "Atualiza\u{e7}\u{e3}o de vers\u{e3}o do Windows (26H2)" } else { "Windows version upgrade (26H2)" });
                            if plan.feature {
                                ui.colored_label(theme::warn_amber(), if pt { "Atualiza a vers\u{e3}o do Windows e exige reiniciar para concluir." } else { "This upgrades the Windows version and needs a restart to finish." });
                            }
                        }
                        if offered[2] { ui.checkbox(&mut plan.store, "Microsoft Store"); }
                        if offered[3] { ui.checkbox(&mut plan.steam, if pt { "Steam e jogos" } else { "Steam and games" }); }
                        if offered[4] { ui.checkbox(&mut plan.other_apps, if pt { "Ferramentas de desenvolvimento e outros atualizadores" } else { "Developer tools and other updaters" }); }
                        if offered[5] {
                            ui.checkbox(&mut plan.nvidia, if pt { "Driver NVIDIA" } else { "NVIDIA driver" });
                            if plan.nvidia {
                                ui.colored_label(theme::warn_amber(), if pt { "A tela pode ficar preta por um momento, e pode ser preciso reiniciar." } else { "The screen can go blank for a moment, and a restart can be needed." });
                            }
                        }
                        if plan.other_apps {
                            ui.label(if pt { "Chocolatey, Topgrade, JDownloader e launchers podem atualizar apps além da lista WinGet, inclusive apps desmarcados acima." } else { "Chocolatey, Topgrade, JDownloader and launchers can update apps outside the WinGet list, including apps unchecked above." });
                        }
                    });
                });
            ui.separator();
            ui.horizontal_wrapped(|ui| {
                cancel = ui.button(if pt { "Voltar" } else { "Back" }).clicked();
                confirm = ui.add_enabled(plan.can_confirm(), egui::Button::new(egui::RichText::new(if pt { "Confirmar e atualizar" } else { "Confirm and update" }).color(theme::on_accent())).fill(theme::accent_green())).clicked();
            });
        });
        if cancel || response.should_close() {
            self.update_plan = None;
        } else if confirm {
            let mut plan = self.update_plan.take().unwrap();
            // Save the AI CLI choices, and do not let winget upgrade an
            // install that this run is about to replace.
            for tool in &plan.ai_cli {
                self.settings.set_ai_cli_channel(&tool.key, &tool.preferred);
                if tool.preferred == "npm" || tool.preferred == "native" {
                    for item in plan.items.iter_mut().filter(|i| i.id == tool.winget_id) {
                        item.selected = false;
                    }
                }
            }
            if !plan.skills.is_empty() {
                let keep = plan
                    .skills
                    .iter()
                    .filter(|s| s.keep)
                    .map(|s| s.name.clone())
                    .collect();
                self.settings.set_agent_skill_keep(keep);
                self.agent_skills = plan.skills.clone();
            }
            if !plan.ai_cli.is_empty() || !plan.skills.is_empty() {
                if let Some(root) = &self.root {
                    if let Err(e) = settings::save_settings(root, &self.settings) {
                        self.push_error(format!("Could not save your update choices: {e}"));
                    }
                }
                self.ai_cli_tools = plan.ai_cli.clone();
            }
            let switching = plan.ai_cli.iter().any(|tool| tool.switch_pending());
            self.selected_update_ids = Some(plan.selected_ids());
            self.cat_apps = !self.selected_update_ids.as_ref().unwrap().is_empty()
                || plan.other_apps
                || switching;
            self.cat_windows_update = plan.windows;
            self.cat_feature_update = plan.feature;
            self.cat_store = plan.store;
            self.cat_steam = plan.steam;
            self.cat_nvidia = plan.nvidia;
            self.run_other_apps = plan.other_apps;
            self.updates_checked = false;
            self.start_run(ctx, false);
        } else if retry {
            if let Some(plan) = &mut self.update_plan {
                plan.loading = true;
                plan.error = None;
            }
            self.check_updates(ctx);
        }
    }

    fn open_update_review(&mut self, mode: &str) {
        let Some(root) = self.root.clone() else {
            return;
        };
        let mut cmd = Command::new("powershell.exe");
        cmd.args([
            "-NoProfile",
            "-NoExit",
            "-ExecutionPolicy",
            "Bypass",
            "-File",
        ]);
        if mode == "ManageResume" {
            cmd.arg(root.join("steps/Manage-SetupResume.ps1"));
        } else {
            cmd.arg(root.join("steps/Review-Updates.ps1"))
                .args(["-Mode", mode]);
        }
        #[cfg(windows)]
        cmd.creation_flags(engine::CREATE_NEW_CONSOLE);
        if let Err(e) = cmd.spawn() {
            self.push_error(format!("Could not open review: {e}"));
        }
    }

    fn draw_update_page(&mut self, ui: &mut egui::Ui, ctx: &egui::Context) {
        let t = self.tr();
        centered_column(ui, 720.0, |ui| {
            let compact = ctx.screen_rect().height() < 650.0;
            ui.add_space(if compact { 2.0 } else { 14.0 });
            let pt = self.lang == Lang::PtBr;
            ui.label(theme::page_title(if pt {
                "Atualizar este PC"
            } else {
                "Update this PC"
            }));
            if !compact {
                ui.label(
                    egui::RichText::new(match (pt, crate::USER_MODE) {
                        (true, false) => "Apps, Windows, Store, Steam e ferramentas de desenvolvimento numa execução. Você revisa a lista antes de qualquer instalação.",
                        (false, false) => "Apps, Windows, the Store, Steam and developer tools in one run. You review the list before anything installs.",
                        (true, true) => "Seus apps, Store, Steam e ferramentas de desenvolvimento numa execução. Você revisa a lista antes de qualquer instalação.",
                        (false, true) => "Your apps, the Store, Steam and developer tools in one run. You review the list before anything installs.",
                    })
                    .color(theme::subtle_text()),
                );
            }
            ui.add_space(if compact { 4.0 } else { 16.0 });
            if !self.is_running {
                let selected = if self.updates_checked
                    && !self.updates_loading
                    && self.updates_error.is_none()
                {
                    self.update_items
                        .iter()
                        .filter(|item| item.selected)
                        .cloned()
                        .collect::<Vec<_>>()
                } else {
                    Vec::new()
                };
                let categories = usize::from(self.cat_windows_update)
                    + usize::from(self.cat_store)
                    + usize::from(self.cat_steam)
                    + usize::from(self.cat_feature_update)
                    + usize::from(self.cat_nvidia)
                    + usize::from(self.run_other_apps);
                if self.updates_checked {
                    ui.add_space(10.0);
                    ui.label(if pt {
                        format!(
                            "Selecionados: {} apps WinGet e {} categorias",
                            selected.len(),
                            categories
                        )
                    } else {
                        format!(
                            "Selected: {} WinGet apps and {} categories",
                            selected.len(),
                            categories
                        )
                    });
                    let enabled = !self.updates_loading
                        && self.updates_error.is_none()
                        && (!selected.is_empty() || categories > 0)
                        && self.root.is_some();
                    if ui
                        .add_enabled(
                            enabled,
                            egui::Button::new(
                                egui::RichText::new(if pt {
                                    "Revisar e atualizar"
                                } else {
                                    "Review and update"
                                })
                                .strong()
                                .color(theme::on_accent()),
                            )
                            .fill(if enabled {
                                theme::accent_green()
                            } else {
                                theme::accent_green_dim()
                            })
                            .min_size(egui::vec2(ui.available_width(), 44.0)),
                        )
                        .clicked()
                    {
                        self.update_plan = Some(crate::updates::UpdatePlan {
                            items: selected,
                            windows: self.cat_windows_update,
                            feature: self.cat_feature_update,
                            store: self.cat_store,
                            steam: self.cat_steam,
                            nvidia: self.cat_nvidia,
                            other_apps: self.run_other_apps,
                            ..Default::default()
                        });
                    }
                }
                ui.add_space(8.0);
                theme::card()
                    .inner_margin(egui::Margin::same(20))
                    .show(ui, |ui| {
                    ui.set_width(ui.available_width());
                    if !self.updates_checked {
                        let label = if self.updates_loading {
                            if pt {
                                "Verificando..."
                            } else {
                                "Checking..."
                            }
                        } else if pt {
                            "Verificar atualizações"
                        } else {
                            "Check for updates"
                        };
                        let mut clicked = false;
                        ui.horizontal_wrapped(|ui| {
                            // Text on the left, the one green button on the right.
                            let button_w = 230.0;
                            ui.allocate_ui_with_layout(
                                egui::vec2((ui.available_width() - button_w).max(240.0), 0.0),
                                egui::Layout::top_down(egui::Align::Min),
                                |ui| {
                                    ui.label(theme::section_title(match (pt, crate::USER_MODE) {
                                        (true, false) => "Tudo incluído por padrão",
                                        (false, false) => "Everything is included by default",
                                        (true, true) => "Tudo o que sua conta pode atualizar",
                                        (false, true) => "Everything your account can update",
                                    }));
                                    ui.label(
                                        egui::RichText::new(if pt {
                                            "Upkeep lista o que tem atualização. Nada é instalado antes de você confirmar."
                                        } else {
                                            "Upkeep lists what has an update. Nothing installs until you confirm."
                                        })
                                        .color(theme::subtle_text()),
                                    );
                                },
                            );
                            ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                                clicked = ui
                                    .add_enabled(
                                        !self.updates_loading && self.root.is_some(),
                                        egui::Button::new(
                                            egui::RichText::new(label)
                                                .font(theme::semibold(16.0))
                                                .color(theme::on_accent()),
                                        )
                                        .fill(theme::accent_green())
                                        .min_size(egui::vec2(180.0, 44.0)),
                                    )
                                    .clicked();
                            });
                        });
                        self.draw_monitor_switch(ui);
                        if clicked {
                            self.update_plan = Some(crate::updates::UpdatePlan {
                                windows: self.cat_windows_update,
                                feature: self.cat_feature_update,
                                store: self.cat_store,
                                steam: self.cat_steam,
                                nvidia: self.cat_nvidia,
                                other_apps: self.run_other_apps,
                                loading: true,
                                ..Default::default()
                            });
                            self.check_updates(ctx);
                        }
                    } else if ui
                        .small_button(if pt {
                            "Verificar novamente"
                        } else {
                            "Check again"
                        })
                        .clicked()
                    {
                        self.check_updates(ctx);
                    }
                    ui.add_space(8.0);
                    ui.add_enabled_ui(!self.updates_loading, |ui| self.draw_update_picker(ui, ctx));
                });
                ui.add_space(8.0);
                ui.add_space(8.0);
                ui.label(theme::section_title(if pt {
                    "O que a execução cobre"
                } else {
                    "What the run covers"
                }));
                ui.label(
                    egui::RichText::new(if pt {
                        "Cada item encontra e atualiza o que tem. Desmarque o que quiser deixar de fora."
                    } else {
                        "Each one finds and updates what it covers. Untick anything to leave it out."
                    })
                    .color(theme::subtle_text()),
                );
                ui.add_space(4.0);
                if crate::USER_MODE {
                    self.cat_nvidia = false;
                    self.cat_windows_update = false;
                    self.cat_feature_update = false;
                    ui.label(egui::RichText::new(if pt { "Versão portátil, sem direitos de administrador: Windows Update, Chocolatey, apps instalados para todos os usuários e serviços ficam de fora." } else { "Portable version, no administrator rights: Windows Update, Chocolatey, apps installed for all users and services are left out." }).color(theme::subtle_text()));
                }
                ui.add_enabled_ui(!crate::USER_MODE, |ui| {
                    source_row(
                        ui,
                        &mut self.cat_windows_update,
                        "Windows Update",
                        if pt {
                            "Atualizações de segurança e qualidade. Nada reinicia sozinho."
                        } else {
                            "Security and quality updates. Nothing restarts on its own."
                        },
                        None,
                    );
                    // Already on 26H2 or later: nothing to offer.
                    if !windows_at_feature_target() {
                        source_row(
                            ui,
                            &mut self.cat_feature_update,
                            t.cat_feature_update,
                            t.cat_feature_update_warn,
                            Some(if pt {
                                "Requer reinício"
                            } else {
                                "Restart needed"
                            }),
                        );
                    }
                });
                source_row(
                    ui,
                    &mut self.cat_store,
                    "Microsoft Store",
                    if pt {
                        "Apps e jogos da Store."
                    } else {
                        "Store apps and games."
                    },
                    None,
                );
                source_row(
                    ui,
                    &mut self.cat_steam,
                    if pt {
                        "Steam e jogos"
                    } else {
                        "Steam and games"
                    },
                    if pt {
                        "Jogos instalados, atualizados pelo Steam."
                    } else {
                        "Installed games, updated through Steam."
                    },
                    None,
                );
                ui.add_enabled_ui(!crate::USER_MODE, |ui| {
                    source_row(
                        ui,
                        &mut self.cat_nvidia,
                        if pt { "Driver NVIDIA" } else { "NVIDIA driver" },
                        if pt {
                            "Só o driver e o áudio, sem o NVIDIA App. Baixa cerca de 1 GB; a tela pode piscar. Ignorado sem placa NVIDIA."
                        } else {
                            "Driver and audio only, without the NVIDIA App. Downloads about 1 GB; the screen can flicker. Skipped without an NVIDIA card."
                        },
                        None,
                    );
                });
                source_row(
                    ui,
                    &mut self.run_other_apps,
                    if pt {
                        "Ferramentas de desenvolvimento e outros atualizadores"
                    } else {
                        "Developer tools and other updaters"
                    },
                    if pt {
                        "Chocolatey (só o que o WinGet não acompanha), topgrade e launchers. Podem atualizar apps desmarcados na lista acima."
                    } else {
                        "Chocolatey (only what winget doesn't track), topgrade and launchers. They can update apps unticked in the list above."
                    },
                    None,
                );
                ui.add_space(12.0);
                ui.collapsing(if pt { "Mais opções" } else { "More options" }, |ui| {
                    ui.collapsing(if pt { "Apps ignorados" } else { "Ignored apps" }, |ui| {
                        self.draw_ignored_updates(ui, ctx)
                    });
                    if ui
                        .button(if pt {
                            "Revisar apps com falha na última execução"
                        } else {
                            "Review apps that failed last time"
                        })
                        .clicked()
                    {
                        match crate::updates::load_failed() {
                            Ok(ids) => {
                                self.update_plan = Some(crate::updates::UpdatePlan {
                                    only_ids: Some(ids),
                                    loading: true,
                                    ..Default::default()
                                });
                                self.check_updates(ctx);
                            }
                            Err(error) => self.updates_error = Some(error),
                        }
                    }
                    if ui
                        .button(if pt {
                            "Gerenciar continuação após reiniciar"
                        } else {
                            "Manage restart continuation"
                        })
                        .clicked()
                    {
                        self.open_update_review("ManageResume");
                    }
                    if ui.button(t.drivers_update_btn).clicked() {
                        self.launch_sdio();
                    }
                    ui.label(egui::RichText::new(t.drivers_update_hint).weak().small());
                });
            } else {
                ui.heading(if pt {
                    "Atualizando sua seleção"
                } else {
                    "Updating your selection"
                });
                ui.label(if pt {
                    "Você pode continuar usando o PC. O resultado aparecerá aqui."
                } else {
                    "You can keep using your PC. The result will appear here."
                });
            }

            // Stop: only while a run is in flight. Once pressed the flag is
            // latched, so it disables itself until EngineExited arrives -
            // pressing it again would do nothing anyway.
            if self.is_running {
                ui.add_space(6.0);
                let stopping = self
                    .engine_stop
                    .as_ref()
                    .is_some_and(|s| s.load(Ordering::Relaxed));
                let stop_button = egui::Button::new(
                    egui::RichText::new(if stopping {
                        t.stopping_button
                    } else {
                        t.stop_cta
                    })
                    .strong()
                    .size(16.0)
                    .color(theme::on_accent()),
                )
                .fill(theme::status_error())
                .min_size(egui::vec2(ui.available_width(), 36.0));
                if ui.add_enabled(!stopping, stop_button).clicked() {
                    self.request_stop();
                    self.push_log("[run] Stop requested - ending the run...".to_string());
                }
            }

            ui.add_space(10.0);

            // Progress (kept visible after completion)
            if self.is_running || self.engine_exit.is_some() {
                ui.add_space(6.0);
                ui.add(
                    egui::ProgressBar::new(self.progress / 100.0)
                        .show_percentage()
                        .animate(self.is_running),
                );
                if self.is_running {
                    ui.horizontal_wrapped(|ui| {
                        if let Some(tr) = self.tracker.as_ref() {
                            let now = self.run_start.map_or(0.0, |s| s.elapsed().as_secs_f32());
                            let left = tr.remaining(now);
                            let eta = if left < 60.0 {
                                t.progress_eta_under_minute.to_string()
                            } else {
                                t.progress_eta_minutes
                                    .replace("{}", &format!("{:.0}", (left / 60.0).ceil()))
                            };
                            ui.label(
                                egui::RichText::new(format!(
                                    "{} {} · {}",
                                    t.progress_phase_prefix,
                                    tr.phase(),
                                    eta
                                ))
                                .small()
                                .color(theme::subtle_text()),
                            );
                        }
                        if let Some(start) = self.run_start {
                            ui.horizontal(|ui| {
                                ui.label(
                                    egui::RichText::new(format!(
                                        "{} {}",
                                        t.elapsed_prefix,
                                        format_duration(start.elapsed())
                                    ))
                                    .small()
                                    .color(theme::subtle_text()),
                                );
                            });
                        }
                    });
                    if let Some(last) = self.last_output {
                        let stale = self.settings.stale_output_warn_sec;
                        if last.elapsed().as_secs() >= stale {
                            ui.colored_label(theme::warn_amber(), t.waiting_for_output);
                        }
                    }
                }
            }

            // Live log tail while running
            if self.is_running {
                ui.add_space(8.0);
                theme::card().show(ui, |ui| {
                    let skip = self.log_lines.len().saturating_sub(10);
                    for line in self.log_lines.iter().skip(skip) {
                        let (tag, is_warn) = extract_tag(line);
                        let color = if is_warn {
                            theme::warn_amber()
                        } else {
                            tag.map_or(theme::log_default(), theme::tag_color)
                        };
                        ui.label(
                            egui::RichText::new(line.as_str())
                                .monospace()
                                .small()
                                .color(color),
                        );
                    }
                });
                if ui.link(t.view_full_log).clicked() {
                    self.page = Page::Advanced;
                    self.active_tab = Tab::Log;
                }
            }

            // Result banner after a run
            if !self.is_running && self.engine_exit.is_some() {
                ui.add_space(8.0);
                let had_summary = self.summary.is_some();
                let mut open_nvclean = false;
                let any_error = self.status.values().any(|s| *s == Status::Error);
                let (title, bg, fg) = if !had_summary {
                    (
                        t.result_no_summary_title,
                        theme::banner_warn_bg(),
                        theme::warn_amber(),
                    )
                } else if any_error {
                    (
                        t.result_issues_title,
                        theme::banner_caution_bg(),
                        theme::warn_amber(),
                    )
                } else {
                    (t.result_ok_title, theme::banner_ok_bg(), theme::status_ok())
                };
                egui::Frame::new()
                    .fill(bg)
                    .corner_radius(egui::CornerRadius::same(10))
                    .inner_margin(egui::Margin::same(14))
                    .show(ui, |ui| {
                        ui.label(egui::RichText::new(title).size(17.0).strong().color(fg));
                        let details = crate::updates::result_details(self.log_lines.iter());
                        if !details.is_empty() {
                            egui::ScrollArea::vertical()
                                .id_salt("result_details")
                                .max_height(220.0)
                                .show(ui, |ui| {
                                    for detail in details {
                                        ui.label(detail);
                                    }
                                });
                        }
                        // steps\Check-NvidiaDriver.ps1 found a newer GPU driver.
                        if let Some(line) = self
                            .log_lines
                            .iter()
                            .rev()
                            .find(|l| l.contains("[nvidia] Driver update available"))
                        {
                            ui.add_space(4.0);
                            ui.horizontal_wrapped(|ui| {
                                ui.label(
                                    egui::RichText::new(line.replace("[nvidia] ", ""))
                                        .color(theme::warn_amber()),
                                );
                                if ui.button(t.tools_open_nvclean).clicked() {
                                    open_nvclean = true;
                                }
                            });
                        }
                        if !had_summary {
                            for line in self
                                .log_lines
                                .iter()
                                .filter(|line| line.starts_with("[guard]"))
                            {
                                ui.label(line);
                            }
                        }
                        ui.add_space(4.0);
                        let cats: [(bool, &str, Category); 5] = [
                            (
                                self.cat_windows_update,
                                t.cat_windows_update,
                                Category::WindowsUpdate,
                            ),
                            (
                                self.cat_feature_update,
                                t.toast_cat_feature_update,
                                Category::FeatureUpdate,
                            ),
                            (self.cat_store, t.toast_cat_store, Category::Store),
                            (self.cat_apps, t.toast_cat_apps, Category::Apps),
                            (self.cat_steam, t.toast_cat_steam, Category::Steam),
                        ];
                        for (checked, label, cat) in cats {
                            if !checked {
                                continue;
                            }
                            let status = self.status(cat);
                            ui.horizontal(|ui| {
                                ui.label(label);
                                ui.label(
                                    egui::RichText::new(status_label(t, status))
                                        .color(status_color(status)),
                                );
                            });
                        }
                        ui.add_space(4.0);
                        ui.horizontal(|ui| {
                            if ui.link(t.view_full_log).clicked() {
                                self.page = Page::Advanced;
                                self.active_tab = Tab::Log;
                            }
                            if ui.link(t.tab_summary).clicked() {
                                self.page = Page::Advanced;
                                self.active_tab = Tab::Summary;
                            }
                        });
                    });
                if open_nvclean {
                    self.open_nvcleanstall();
                }
            }
            ui.add_space(16.0);
        });
    }

    fn status(&self, cat: Category) -> Status {
        self.status.get(&cat).copied().unwrap_or(Status::Idle)
    }

    fn draw_bottom_status(&self, ctx: &egui::Context) {
        let t = self.tr();
        egui::TopBottomPanel::bottom("bottom_status").show(ctx, |ui| {
            ui.horizontal_wrapped(|ui| {
                let run_state = if self.is_running {
                    t.status_running.to_string()
                } else if let Some(exit) = self.engine_exit {
                    let had_summary = self.summary.is_some();
                    let any_error = self.status.values().any(|s| *s == Status::Error);
                    let completed = |any_error: bool| {
                        if any_error {
                            t.status_completed_with_issues.to_string()
                        } else {
                            t.status_completed.to_string()
                        }
                    };
                    match exit {
                        EngineExit::Code(0) => completed(any_error),
                        // A watchdog stop after a real summary was parsed is
                        // the expected end of every run (the bat trails with
                        // `timeout /t 60`), not a failure.
                        EngineExit::Stopped if had_summary => completed(any_error),
                        // Stopped with no summary ever received: the engine
                        // died or hung early in the run. This *is* the
                        // scary case worth calling out distinctly.
                        EngineExit::Stopped => t.status_engine_no_summary.to_string(),
                        EngineExit::Code(_) if had_summary => completed(true),
                        EngineExit::Code(code) => i18n::status_failed(self.lang, code),
                    }
                } else {
                    t.status_idle.to_string()
                };
                ui.label(run_state).on_hover_text(
                    self.bat_path
                        .as_ref()
                        .map(|p| p.display().to_string())
                        .unwrap_or_default(),
                );

                if let Some(err) = &self.last_error {
                    ui.separator();
                    ui.colored_label(theme::status_error(), t.last_error_prefix)
                        .on_hover_text(err);
                }

                // Right-aligned block. In a right_to_left layout the first
                // widget added is the rightmost one, so the credit pins to the
                // far right and the run timer sits to its left.
                ui.horizontal(|ui| {
                    ui.hyperlink_to(
                        egui::RichText::new(format!("v{} - {AUTHOR}", env!("CARGO_PKG_VERSION")))
                            .small()
                            .weak(),
                        REPO_URL,
                    )
                    .on_hover_text(REPO_URL);

                    if self.is_running {
                        if let Some(start) = self.run_start {
                            ui.separator();
                            ui.label(format_duration(start.elapsed()));
                        }
                    }
                });
            });
        });
    }

    fn draw_advanced_page(&mut self, ui: &mut egui::Ui, ctx: &egui::Context) {
        let t = self.tr();
        ui.horizontal_wrapped(|ui| {
            ui.selectable_value(&mut self.active_tab, Tab::Log, t.tab_log);
            ui.selectable_value(&mut self.active_tab, Tab::Summary, t.tab_summary);
            ui.selectable_value(&mut self.active_tab, Tab::Pins, t.tab_pins);
            if !crate::USER_MODE {
                ui.selectable_value(&mut self.active_tab, Tab::DriverStore, t.tab_driver_store);
            }
        });
        ui.separator();

        match self.active_tab {
            Tab::Log => self.draw_log_tab(ui),
            Tab::Summary => self.draw_summary_tab(ui),
            Tab::Pins => self.draw_pins_tab(ui, ctx),
            Tab::DriverStore => self.draw_driver_store_tab(ui, ctx),
        }
    }

    /// Startup & Services page: what runs automatically, with per-item
    /// on/off switches (Task Manager's own StartupApproved mechanism) and
    /// per-service start-type control, explained via Windows' descriptions.
    fn draw_system_page(&mut self, ui: &mut egui::Ui, ctx: &egui::Context) {
        let t = self.tr();
        ui.add_space(6.0);
        ui.label(theme::page_title(t.system_title));
        ui.label(egui::RichText::new(t.system_subtitle).color(theme::subtle_text()));
        ui.add_space(6.0);
        ui.horizontal_wrapped(|ui| {
            for (section, label) in [
                (SystemSection::Startup, t.tab_startup),
                (SystemSection::Tasks, t.tab_tasks),
                (SystemSection::Services, t.tab_services),
            ] {
                if tab_button(ui, self.system_section == section, label, 15.0).clicked() {
                    self.system_section = section;
                }
            }
            ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                if ui
                    .button(t.system_export_button)
                    .on_hover_text(t.system_export_hover)
                    .clicked()
                {
                    self.spawn_export_report();
                }
                ui.checkbox(&mut self.system_show_advanced, t.system_advanced_label)
                    .on_hover_text(t.system_advanced_hover);
            });
        });
        ui.separator();
        match self.system_section {
            SystemSection::Startup => self.draw_startup_section(ui, ctx),
            SystemSection::Tasks => self.draw_tasks_section(ui, ctx),
            SystemSection::Services => self.draw_services_section(ui, ctx),
        }
        self.draw_bulk_off_dialog(ctx);
    }

    /// Scheduled tasks with boot/logon triggers — the ones that slow down
    /// sign-in — with the same toggle + advice treatment as startup items.
    fn draw_tasks_section(&mut self, ui: &mut egui::Ui, ctx: &egui::Context) {
        let t = self.tr();
        if !self.tasks_fetched {
            self.refresh_tasks(ctx);
        }
        ui.label(egui::RichText::new(t.tasks_intro).weak());
        ui.add_space(4.0);
        ui.horizontal(|ui| {
            if ui
                .add_enabled(!self.tasks_loading, egui::Button::new(t.drivers_refresh))
                .clicked()
            {
                self.refresh_tasks(ctx);
            }
            if ui.button(t.tasks_open_scheduler).clicked() {
                open_windows_target("taskschd.msc");
            }
            let safe_off: Vec<TaskEntry> = self
                .tasks
                .iter()
                .filter(|s| {
                    s.enabled() && matches!(task_advice(s).map(|e| e.advice), Some(Advice::SafeOff))
                })
                .cloned()
                .collect();
            if !safe_off.is_empty()
                && ui
                    .add_enabled(
                        self.tasks_busy.is_none(),
                        egui::Button::new(i18n::bulk_off_button(self.lang, safe_off.len())),
                    )
                    .on_hover_text(t.bulk_off_hover)
                    .clicked()
            {
                self.bulk_off = Some(BulkOff::Tasks(safe_off));
            }
            if self.tasks_loading {
                ui.add(egui::Spinner::new());
                ui.label(t.tasks_loading);
            }
            if let Some(err) = &self.tasks_error {
                ui.colored_label(theme::status_error(), err);
            }
            ui.label(t.filter_label);
            ui.text_edit_singleline(&mut self.tasks_filter);
        });
        ui.add_space(6.0);

        let lang = self.lang;
        let show_advanced = self.system_show_advanced;
        let is_protected =
            |s: &TaskEntry| matches!(task_advice(s).map(|e| e.advice), Some(Advice::Keep));
        let hidden_count = if show_advanced {
            0
        } else {
            self.tasks.iter().filter(|s| is_protected(s)).count()
        };
        if hidden_count > 0 {
            ui.label(
                egui::RichText::new(i18n::hidden_items(lang, hidden_count))
                    .small()
                    .color(theme::subtle_text()),
            );
        }
        let filter = self.tasks_filter.to_lowercase();
        let mut rows: Vec<(TaskEntry, Option<f64>)> = self
            .tasks
            .iter()
            .filter(|s| show_advanced || !is_protected(s))
            .filter(|s| {
                filter.is_empty()
                    || s.name.to_lowercase().contains(&filter)
                    || s.path.to_lowercase().contains(&filter)
            })
            .map(|s| {
                let secs = system::boot_time_for(&self.boot_times, &s.name);
                (s.clone(), secs)
            })
            .collect();
        let mut sort = self.tasks_sort;
        rows.sort_by(|(a, ta), (b, tb)| {
            let ord = match sort.field {
                // asc = enabled first ("On" on top).
                SortField::Status => b.enabled().cmp(&a.enabled()),
                // Must use the same lookup as the badge, or sorting by the
                // Advice column doesn't group by what the column shows.
                SortField::Advice => {
                    advice_sort_rank(task_advice(a)).cmp(&advice_sort_rank(task_advice(b)))
                }
                SortField::Time => cmp_time(*ta, *tb),
                _ => std::cmp::Ordering::Equal,
            }
            .then_with(|| a.name.to_lowercase().cmp(&b.name.to_lowercase()));
            if sort.asc {
                ord
            } else {
                ord.reverse()
            }
        });
        let busy = self.tasks_busy.clone();
        let kept = self.startup_choices.clone();
        let mut toggle: Option<TaskEntry> = None;

        egui::ScrollArea::vertical()
            .auto_shrink([false, false])
            .show(ui, |ui| {
                egui_extras::TableBuilder::new(ui)
                    .striped(true)
                    .column(egui_extras::Column::initial(108.0).at_least(72.0))
                    .column(egui_extras::Column::initial(148.0).at_least(96.0))
                    .column(egui_extras::Column::initial(70.0).at_least(52.0))
                    .column(egui_extras::Column::initial(240.0).at_least(140.0))
                    .column(egui_extras::Column::initial(150.0).at_least(90.0))
                    .column(egui_extras::Column::remainder().at_least(180.0))
                    .header(20.0, |mut header| {
                        header.col(|ui| {
                            sort_header(ui, t.startup_col_enabled, SortField::Status, &mut sort);
                        });
                        header.col(|ui| {
                            sort_header(ui, t.advice_col, SortField::Advice, &mut sort);
                        });
                        header.col(|ui| {
                            sort_header(ui, t.time_col, SortField::Time, &mut sort);
                        });
                        header.col(|ui| {
                            sort_header(ui, t.startup_col_name, SortField::Name, &mut sort);
                        });
                        header.col(|ui| {
                            ui.strong(t.when_col);
                        });
                        header.col(|ui| {
                            ui.strong(t.what_col);
                        });
                    })
                    .body(|body| {
                        body.rows(24.0, rows.len(), |mut row| {
                            let (s, secs) = &rows[row.index()];
                            row.col(|ui| {
                                let this_busy = busy.as_deref() == Some(s.name.as_str());
                                let label = if s.enabled() {
                                    t.startup_on
                                } else {
                                    t.startup_off
                                };
                                let button = Switch {
                                    on: s.enabled(),
                                    busy: this_busy,
                                    label,
                                };
                                let mut resp = ui.add_enabled(busy.is_none(), button);
                                if !s.enabled() && kept.keeps_task(s) {
                                    resp = resp.on_hover_text(t.kept_off_hover);
                                }
                                if resp.clicked() {
                                    toggle = Some(s.clone());
                                }
                            });
                            row.col(|ui| {
                                advice_badge(ui, t, lang, task_advice(s));
                            });
                            row.col(|ui| {
                                time_cell(ui, *secs);
                            });
                            row.col(|ui| {
                                let text = if s.enabled() {
                                    egui::RichText::new(&s.name)
                                } else {
                                    egui::RichText::new(&s.name).color(theme::subtle_text())
                                };
                                ui.add(egui::Label::new(text).truncate())
                                    .on_hover_text(format!("{}{}", s.path, s.name));
                            });
                            row.col(|ui| {
                                let when = i18n::task_when(lang, &s.when);
                                ui.add(
                                    egui::Label::new(egui::RichText::new(&when).small()).truncate(),
                                )
                                .on_hover_text(&when);
                            });
                            row.col(|ui| {
                                // Curated note > the task's own description >
                                // what it launches. Folder + command on hover.
                                let what = match task_advice(s) {
                                    Some(e) => e.note(lang).to_string(),
                                    None if !s.description.is_empty() => s.description.clone(),
                                    None => {
                                        i18n::runs_at_signin(lang, &system::exe_name(&s.command))
                                    }
                                };
                                ui.add(
                                    egui::Label::new(
                                        egui::RichText::new(&what)
                                            .small()
                                            .color(theme::subtle_text()),
                                    )
                                    .truncate(),
                                )
                                .on_hover_text(format!(
                                    "{what}\n\n{}{}\n{}",
                                    s.path, s.name, s.command
                                ));
                            });
                        });
                    });
            });
        self.tasks_sort = sort;

        if let Some(entry) = toggle {
            self.spawn_toggle_task(ctx, entry);
        }
    }

    fn reload_startup_choices(&mut self) {
        if let Some(p) = crate::choices::Choices::default_path() {
            self.startup_choices = crate::choices::Choices::load(&p);
        }
    }

    /// Applies a scheduled-task enable/disable in the background, then
    /// re-queries the list.
    fn spawn_toggle_task(&mut self, ctx: &egui::Context, entry: TaskEntry) {
        self.tasks_busy = Some(entry.name.clone());
        let tx = self.tx.clone();
        let ctx = ctx.clone();
        std::thread::spawn(move || {
            let enable = !entry.enabled();
            match system::set_task_enabled(&entry.path, &entry.name, enable) {
                Ok(()) => {
                    if let Err(e) = crate::choices::update(|c| c.set_task(&entry, enable)) {
                        let _ = tx.send(AppEvent::Error(e));
                    }
                }
                Err(e) => {
                    let _ = tx.send(AppEvent::Error(format!(
                        "Task toggle '{}' failed: {e}",
                        entry.name
                    )));
                }
            }
            let list = system::query_tasks(Duration::from_secs(90));
            let _ = tx.send(AppEvent::TaskList(list));
            ctx.request_repaint();
        });
    }

    fn draw_log_tab(&self, ui: &mut egui::Ui) {
        let row_height = ui.text_style_height(&egui::TextStyle::Monospace);
        let n = self.log_lines.len();
        egui::ScrollArea::vertical()
            .stick_to_bottom(true)
            .auto_shrink([false, false])
            .show_rows(ui, row_height, n, |ui, range| {
                for i in range {
                    if let Some(line) = self.log_lines.get(i) {
                        let (tag, is_warn) = extract_tag(line);
                        let color = if is_warn {
                            theme::warn_amber()
                        } else if line.starts_with("[stderr]") {
                            theme::status_error()
                        } else {
                            tag.map_or(theme::log_default(), theme::tag_color)
                        };
                        ui.label(egui::RichText::new(line).monospace().color(color));
                    }
                }
            });
    }

    fn draw_summary_tab(&self, ui: &mut egui::Ui) {
        let t = self.tr();
        egui::ScrollArea::vertical()
            .auto_shrink([false, false])
            .show(ui, |ui| {
                for detail in crate::updates::result_details(self.log_lines.iter()) {
                    ui.label(detail);
                }
                ui.add_space(8.0);
                match &self.summary {
                    None => {
                        let message = if self.engine_exit.is_some() {
                            t.status_engine_no_summary
                        } else {
                            t.summary_empty
                        };
                        ui.label(egui::RichText::new(message).weak().italics());
                        if self.engine_exit.is_some() {
                            for line in self
                                .log_lines
                                .iter()
                                .filter(|line| line.starts_with("[guard]"))
                            {
                                ui.label(line);
                            }
                        }
                    }
                    Some(summary) => {
                        let rows: Vec<(&str, &Option<String>)> = vec![
                            ("winget", &summary.winget),
                            ("AI CLIs", &summary.ai_clis),
                            ("Agent skills", &summary.agent_skills),
                            ("topgrade", &summary.topgrade),
                            (t.cat_windows_update, &summary.windows_update),
                            (t.cat_feature_update, &summary.feature_update),
                            (t.summary_row_store, &summary.store),
                            (t.summary_row_steam, &summary.steam),
                            ("JDownloader", &summary.jdownloader),
                            ("G HUB", &summary.ghub),
                            ("RustDesk", &summary.rustdesk),
                            ("NVIDIA", &summary.nvidia),
                            ("EA app", &summary.ea_app),
                        ];
                        egui::Grid::new("summary_grid")
                            .num_columns(2)
                            .spacing([16.0, 6.0])
                            .show(ui, |ui| {
                                for (label, value) in rows {
                                    if let Some(v) = value {
                                        ui.label(label);
                                        // Same rule as the status chips - see
                                        // `summary_value_is_ok`.
                                        let color = if summary_value_is_ok(v) {
                                            theme::status_ok()
                                        } else if summary_value_is_skipped(v) {
                                            theme::status_skipped()
                                        } else {
                                            theme::status_error()
                                        };
                                        ui.colored_label(color, v);
                                        ui.end_row();
                                    }
                                }
                                if let Some(d) = &summary.duration {
                                    ui.label(t.summary_row_duration);
                                    ui.label(d);
                                    ui.end_row();
                                }
                                if let Some(log) = &summary.log_path {
                                    ui.label(t.summary_row_log_file);
                                    ui.label(log);
                                    ui.end_row();
                                }
                            });
                    }
                }

                ui.add_space(12.0);
                if let Some(exit) = self.engine_exit {
                    let had_summary = self.summary.is_some();
                    let (color, text) = match exit {
                        EngineExit::Code(0) => (theme::status_ok(), "0".to_string()),
                        EngineExit::Code(code) => (theme::status_error(), code.to_string()),
                        EngineExit::Stopped if had_summary => {
                            (theme::status_ok(), t.summary_exit_stopped.to_string())
                        }
                        EngineExit::Stopped => {
                            (theme::status_error(), t.summary_exit_stopped.to_string())
                        }
                    };
                    ui.colored_label(color, format!("{} {text}", t.summary_exit_code_prefix));
                }
            });
    }

    fn draw_tools_page(&mut self, ui: &mut egui::Ui) {
        let t = self.tr();
        centered_column(ui, 720.0, |ui| {
            ui.add_space(14.0);
            ui.label(theme::page_title(t.tools_title));
            ui.label(egui::RichText::new(t.tools_subtitle).color(theme::subtle_text()));
            ui.add_space(10.0);

            #[derive(Clone, Copy, PartialEq)]
            enum Action {
                Sdio,
                Rapr,
                NvRecommended,
                NvAuto,
                NvOpen,
                Winutil,
            }
            let mut action: Option<Action> = None;

            theme::card().show(ui, |ui| {
                ui.strong(t.tools_group_drivers);
                ui.add_space(4.0);
                for (label, desc, act) in [
                    (t.tools_open_sdio, t.tools_sdio_desc, Action::Sdio),
                    (t.tools_open_rapr, t.tools_rapr_desc, Action::Rapr),
                    (
                        t.tools_nvidia_auto,
                        t.tools_nvidia_auto_desc,
                        Action::NvAuto,
                    ),
                    (
                        t.tools_nvclean_recommended,
                        t.tools_nvclean_reco_desc,
                        Action::NvRecommended,
                    ),
                    (
                        t.tools_open_nvclean,
                        t.tools_nvclean_open_desc,
                        Action::NvOpen,
                    ),
                ] {
                    ui.horizontal(|ui| {
                        if ui
                            .add_sized([340.0, 32.0], egui::Button::new(label))
                            .clicked()
                        {
                            action = Some(act);
                        }
                        ui.label(
                            egui::RichText::new(desc)
                                .small()
                                .color(theme::subtle_text()),
                        );
                    });
                }
            });

            ui.add_space(8.0);
            theme::card().show(ui, |ui| {
                ui.strong(t.tools_group_system);
                ui.add_space(4.0);
                ui.horizontal(|ui| {
                    if ui
                        .add_sized([340.0, 32.0], egui::Button::new(t.tools_open_winutil))
                        .clicked()
                    {
                        action = Some(Action::Winutil);
                    }
                    ui.label(
                        egui::RichText::new(t.tools_winutil_desc)
                            .small()
                            .color(theme::subtle_text()),
                    );
                });
            });
            ui.add_space(16.0);

            match action {
                Some(Action::Sdio) => self.launch_sdio(),
                Some(Action::Rapr) => {
                    // Re-run autodiscovery so a just-installed RAPR is found
                    // without restarting the dashboard.
                    if let Some(root) = &self.root {
                        self.settings = settings::load_settings(root);
                    }
                    let path = self.settings.rapr_path.clone();
                    if path.is_empty() || !Path::new(&path).is_file() {
                        // Not installed: fetch it via winget in a visible
                        // console; autodiscovery picks it up on next launch.
                        let mut cmd = Command::new("cmd");
                        cmd.args([
                            "/c",
                            "winget install --id lostindark.DriverStoreExplorer -e --accept-package-agreements --accept-source-agreements && pause",
                        ]);
                        #[cfg(windows)]
                        cmd.creation_flags(engine::CREATE_NEW_CONSOLE);
                        match cmd.spawn() {
                            Ok(_) => self.push_log(
                                "[tools] Driver Store Explorer not found - installing via winget; try the button again once it finishes.".to_string(),
                            ),
                            Err(e) => self.push_error(format!("winget launch failed: {e}")),
                        }
                    } else if let Err(e) = spawn_detached(Path::new(&path), &[]) {
                        self.push_error(format!("Failed to launch DriverStoreExplorer: {e}"));
                    }
                }
                Some(Action::NvRecommended) => {
                    let pkg = self.settings.nvclean_package_path.clone();
                    if !pkg.is_empty() && Path::new(&pkg).is_file() {
                        match spawn_detached(Path::new(&pkg), &["-y", "-noreboot"]) {
                            Ok(()) => {
                                self.push_log(
                                    "[drivers] Running prebuilt NVCleanstall package..."
                                        .to_string(),
                                );
                            }
                            Err(e) => {
                                self.push_error(format!("Failed to run NVCleanstall package: {e}"));
                            }
                        }
                    } else {
                        self.nvclean_help_open = true;
                    }
                }
                Some(Action::NvAuto) => {
                    // Fully automatic clean driver: query NVIDIA, download,
                    // extract core-only, silent install. Visible console.
                    if let Some(root) = &self.root {
                        let script = root.join("Get-NvidiaDriver.ps1");
                        let mut cmd = Command::new("powershell.exe");
                        cmd.args(["-NoProfile", "-ExecutionPolicy", "Bypass", "-File"]);
                        cmd.arg(&script);
                        cmd.args(["-Install", "-KeepAudio"]);
                        #[cfg(windows)]
                        cmd.creation_flags(engine::CREATE_NEW_CONSOLE);
                        match cmd.spawn() {
                            Ok(_) => self.push_log(
                                "[drivers] Clean NVIDIA driver update started in its own window."
                                    .to_string(),
                            ),
                            Err(e) => {
                                self.push_error(format!("Failed to start driver update: {e}"))
                            }
                        }
                    }
                }
                Some(Action::NvOpen) => {
                    // Re-discover, then auto-download the portable if absent.
                    if let Some(root) = &self.root {
                        self.settings = settings::load_settings(root);
                    }
                    self.open_nvcleanstall();
                }
                Some(Action::Winutil) => {
                    let mut cmd = Command::new("powershell.exe");
                    cmd.args([
                        "-NoProfile",
                        "-ExecutionPolicy",
                        "Bypass",
                        "-Command",
                        &self.settings.winutil_command,
                    ]);
                    #[cfg(windows)]
                    cmd.creation_flags(engine::CREATE_NEW_CONSOLE);
                    if let Err(e) = cmd.spawn() {
                        self.push_error(format!("Failed to open winutil: {e}"));
                    }
                }
                None => {}
            }
        });
    }

    /// Opens NVCleanstall, downloading the portable copy first when it is
    /// not configured. Used by Tools and by the post-run driver notice.
    fn open_nvcleanstall(&mut self) {
        let path = self.settings.nvclean_path.clone();
        if path.is_empty() || !Path::new(&path).is_file() {
            if let Some(root) = &self.root {
                let script = root.join("Get-NVCleanstall.ps1");
                let mut cmd = Command::new("powershell.exe");
                cmd.args(["-NoProfile", "-ExecutionPolicy", "Bypass", "-File"]);
                cmd.arg(&script);
                cmd.arg("-Open");
                #[cfg(windows)]
                cmd.creation_flags(engine::CREATE_NEW_CONSOLE);
                match cmd.spawn() {
                    Ok(_) => self.push_log(
                        "[drivers] Downloading portable NVCleanstall - it opens when ready."
                            .to_string(),
                    ),
                    Err(e) => self.push_error(format!("Failed to start download: {e}")),
                }
            }
        } else if let Err(e) = spawn_detached(Path::new(&path), &[]) {
            self.push_error(format!("Failed to launch NVCleanstall: {e}"));
        }
    }

    fn draw_install_page(&mut self, ui: &mut egui::Ui) {
        let t = self.tr();
        let lang = self.lang;
        centered_column(ui, 860.0, |ui| {
            ui.add_space(14.0);
            ui.label(theme::page_title(t.install_title));
            ui.label(egui::RichText::new(t.install_subtitle).color(theme::subtle_text()));
            ui.add_space(10.0);

            if self.presets.is_empty() {
                ui.label(egui::RichText::new(t.tools_no_presets).weak());
            }

            // Step 1 (optional): pack cards, which just pre-check a set.
            let mut clicked_pack: Option<String> = None;
            ui.horizontal_wrapped(|ui| {
                for (slug, count) in &self.presets {
                    let (name, desc) = i18n::preset_display(lang, slug);
                    let display_name = if name.is_empty() { slug.as_str() } else { name };
                    let selected = self.bundle_preset.as_deref() == Some(slug.as_str());
                    let frame = if selected {
                        theme::card_selected()
                    } else {
                        theme::card()
                    };
                    let resp = frame
                        .show(ui, |ui| {
                            ui.set_width(ui.available_width().min(240.0));
                            ui.set_min_height(96.0);
                            ui.vertical(|ui| {
                                ui.label(egui::RichText::new(display_name).size(17.0).strong());
                                ui.label(
                                    egui::RichText::new(desc)
                                        .small()
                                        .color(theme::subtle_text()),
                                );
                                ui.label(
                                    egui::RichText::new(format!("{count} {}", t.pack_apps_suffix))
                                        .small()
                                        .color(theme::subtle_text()),
                                );
                            });
                        })
                        .response
                        .interact(egui::Sense::click());
                    if resp.hovered() {
                        ui.ctx().set_cursor_icon(egui::CursorIcon::PointingHand);
                    }
                    if resp.clicked() {
                        clicked_pack = Some(slug.clone());
                    }
                }
            });

            if let Some(slug) = clicked_pack {
                if let Some(root) = self.root.clone() {
                    match load_bundle(&root, Some(&slug)) {
                        Ok(apps) => {
                            self.bundle_apps = apps;
                            self.bundle_optional = load_optional(&root, &slug);
                            self.bundle_preset = Some(slug);
                        }
                        Err(e) => {
                            let prefix = t.bundle_load_failed_prefix;
                            self.push_error(format!("{prefix} {e}"));
                        }
                    }
                }
            }

            // Step 2: per-app selection
            if !self.bundle_apps.is_empty() {
                ui.add_space(10.0);
                ui.label(egui::RichText::new(t.install_step2_hint).color(theme::subtle_text()));
                let selected_count = self.bundle_apps.iter().filter(|a| a.selected).count();
                let pt = lang == Lang::PtBr;
                // The pack's optional extras, unticked, where they are seen.
                if !self.bundle_optional.is_empty() {
                    ui.add_space(4.0);
                    ui.label(theme::label_strong(if pt {
                        "Opcionais deste pacote"
                    } else {
                        "Optional for this pack"
                    }));
                    ui.horizontal_wrapped(|ui| {
                        for slug in &self.bundle_optional {
                            if let Some(app) = self.bundle_apps.iter_mut().find(|a| &a.slug == slug)
                            {
                                let desc = app.description_for(lang).to_string();
                                let resp = ui.checkbox(&mut app.selected, app.name.clone());
                                if !desc.is_empty() {
                                    resp.on_hover_text(desc);
                                }
                                ui.add_space(12.0);
                            }
                        }
                    });
                    ui.add_space(6.0);
                }
                ui.horizontal_wrapped(|ui| {
                    ui.add(
                        egui::TextEdit::singleline(&mut self.install_query)
                            .hint_text(if pt { "Pesquisar apps" } else { "Search apps" })
                            .desired_width(280.0_f32.min(ui.available_width())),
                    );
                    if !self.install_query.is_empty() && ui.small_button("\u{2715}").clicked() {
                        self.install_query.clear();
                    }
                    if ui.small_button(t.bundle_select_all).clicked() {
                        for a in &mut self.bundle_apps {
                            a.selected = true;
                        }
                    }
                    if ui.small_button(t.bundle_select_none).clicked() {
                        for a in &mut self.bundle_apps {
                            a.selected = false;
                        }
                    }
                    ui.label(
                        egui::RichText::new(if pt {
                            format!("{selected_count} selecionados")
                        } else {
                            format!("{selected_count} selected")
                        })
                        .color(theme::subtle_text()),
                    );
                });
                let query = self.install_query.trim().to_lowercase();
                let matches = |a: &BundleApp| {
                    query.is_empty()
                        || a.name.to_lowercase().contains(&query)
                        || a.winget.to_lowercase().contains(&query)
                        || a.description_for(lang).to_lowercase().contains(&query)
                };
                let shown = self.bundle_apps.iter().filter(|a| matches(a)).count();
                if shown == 0 {
                    ui.label(
                        egui::RichText::new(if pt {
                            "Nenhum app corresponde à pesquisa."
                        } else {
                            "No app matches the search."
                        })
                        .color(theme::subtle_text()),
                    );
                }

                if shown > 0 {
                    theme::card().show(ui, |ui| {
                        // Columns per category: name + visible description, with
                        // full details (ids, category) on hover. At least 2; more
                        // on a wide window so a long catalog doesn't turn into
                        // one tall, mostly-empty-on-the-sides scroll.
                        const MIN_COL_W: f32 = 300.0;
                        let cols = ((ui.available_width() - 36.0) / MIN_COL_W)
                            .floor()
                            .clamp(2.0, 4.0) as usize;
                        let col_w = ((ui.available_width() - 36.0).max(0.0) / cols as f32).max(0.0);
                        let apps = &mut self.bundle_apps;
                        let mut i = 0;
                        while i < apps.len() {
                            let cat = apps[i].category.clone();
                            let end = apps[i..]
                                .iter()
                                .position(|a| a.category != cat)
                                .map_or(apps.len(), |p| i + p);
                            if !apps[i..end].iter().any(&matches) {
                                i = end;
                                continue;
                            }
                            ui.add_space(6.0);
                            ui.label(theme::section_title(i18n::category_display(lang, &cat)));
                            egui::Grid::new(format!("apps_grid_{cat}"))
                                .num_columns(cols)
                                .min_col_width(col_w)
                                .max_col_width(col_w)
                                .spacing([12.0, 4.0])
                                .show(ui, |ui| {
                                    for (j, app) in
                                        apps[i..end].iter_mut().filter(|a| matches(a)).enumerate()
                                    {
                                        ui.vertical(|ui| {
                                            ui.set_width(col_w);
                                            // Names are semibold whether ticked or
                                            // not; the larger checkbox shows the state.
                                            let name = theme::label_strong(&app.name);
                                            let desc = app.description_for(lang).to_string();
                                            let mut hover = desc.clone();
                                            if !app.winget.is_empty() && app.winget != "na" {
                                                hover.push_str(&format!(
                                                    "\n\nwinget: {}",
                                                    app.winget
                                                ));
                                            }
                                            if !app.choco.is_empty() && app.choco != "na" {
                                                hover.push_str(&format!("\nchoco: {}", app.choco));
                                            }
                                            let resp = ui.checkbox(&mut app.selected, name);
                                            if !hover.is_empty() {
                                                resp.on_hover_text(&hover);
                                            }
                                            if !desc.is_empty() {
                                                // Indented under the name, directly
                                                // below it (a horizontal row would
                                                // add a full control height of gap).
                                                // Wrapped, not truncated: this is the
                                                // app's whole visible description.
                                                ui.spacing_mut().item_spacing.y = 0.0;
                                                let d = desc_pad().show(ui, |ui| {
                                                    ui.add(
                                                        egui::Label::new(
                                                            egui::RichText::new(&desc)
                                                                .small()
                                                                .color(theme::subtle_text()),
                                                        )
                                                        .wrap(),
                                                    )
                                                });
                                                d.inner.on_hover_text(&hover);
                                            }
                                        });
                                        if (j + 1) % cols == 0 {
                                            ui.end_row();
                                        }
                                    }
                                    ui.end_row();
                                });
                            i = end;
                        }
                    });
                }

                ui.add_space(8.0);
                let install_label = i18n::bundle_install_selected(lang, selected_count);
                let install_button = egui::Button::new(
                    egui::RichText::new(install_label)
                        .strong()
                        .size(17.0)
                        .color(theme::on_accent()),
                )
                .fill(if selected_count > 0 {
                    theme::accent_green()
                } else {
                    theme::accent_green_dim()
                })
                .min_size(egui::vec2(ui.available_width(), 44.0));
                if ui.add_enabled(selected_count > 0, install_button).clicked() {
                    self.spawn_install();
                }
                ui.label(
                    egui::RichText::new(t.install_console_note)
                        .small()
                        .color(theme::subtle_text()),
                );
            } else {
                // Catalog missing or unparsable: apps.json is loaded at
                // startup, so an empty list here means that load failed.
                ui.add_space(10.0);
                ui.label(
                    egui::RichText::new(format!("{} apps.json", t.bundle_load_failed_prefix))
                        .weak(),
                );
            }
            ui.add_space(16.0);
        });
    }

    /// Launches Install-Apps.ps1 for the currently selected bundle apps in a
    /// visible console so the user can watch progress.
    fn spawn_install(&mut self) {
        let Some(root) = self.root.clone() else {
            return;
        };
        let slugs: Vec<String> = self
            .bundle_apps
            .iter()
            .filter(|a| a.selected)
            .map(|a| a.slug.clone())
            .collect();
        if slugs.is_empty() {
            return;
        }
        let script = root.join("Install-Apps.ps1");
        let mut cmd = Command::new("powershell.exe");
        cmd.args(["-NoProfile", "-ExecutionPolicy", "Bypass", "-File"]);
        cmd.arg(&script);
        // Comma-joined single argument; Install-Apps.ps1 splits it.
        cmd.args(["-Apps", &slugs.join(",")]);
        #[cfg(windows)]
        cmd.creation_flags(engine::CREATE_NEW_CONSOLE);
        match cmd.spawn() {
            Ok(_) => {
                self.push_log(format!(
                    "[apps] Installing {} app(s) from pack '{}'...",
                    slugs.len(),
                    self.bundle_preset.as_deref().unwrap_or("custom")
                ));
            }
            Err(e) => self.push_error(format!("Failed to start Install-Apps.ps1: {e}")),
        }
    }

    /// "New PC" page: guided one-click setup for a fresh Windows install,
    /// with each phase explained in plain language.
    fn draw_newpc_page(&mut self, ui: &mut egui::Ui) {
        let t = self.tr();
        let lang = self.lang;
        centered_column(ui, 760.0, |ui| {
            ui.add_space(14.0);
            ui.label(theme::page_title(t.setup_title));
            ui.label(egui::RichText::new(t.setup_subtitle).color(theme::subtle_text()));
            ui.add_space(10.0);

            explained_phase(
                ui,
                &mut self.newpc_restore,
                t.setup_restore_title,
                t.setup_restore_desc,
                |_| {},
            );
            explained_phase(
                ui,
                &mut self.newpc_sac_off,
                t.setup_sac_title,
                t.setup_sac_desc,
                |_| {},
            );

            // The tweak/toggle selection is shared with the Optimize page,
            // so reviewing it in either place edits the same set.
            let details = t.setup_details_header;
            let caution_badge = t.optimize_caution_badge;
            let opt_tweaks = &mut self.opt_tweaks;
            explained_phase(
                ui,
                &mut self.newpc_tweaks,
                t.setup_tweaks_title,
                t.setup_tweaks_desc,
                |ui| {
                    egui::CollapsingHeader::new(egui::RichText::new(details).small())
                        .id_salt("newpc_tweaks_details")
                        .show(ui, |ui| {
                            for (i, tw) in optimize::TWEAKS.iter().enumerate() {
                                let (title, why) = i18n::tweak_text(lang, tw.slug);
                                let badge = tw.caution.then_some(caution_badge);
                                option_row(ui, &mut opt_tweaks[i], title, why, badge);
                            }
                        });
                },
            );

            let opt_toggles = &mut self.opt_toggles;
            explained_phase(
                ui,
                &mut self.newpc_toggles,
                t.setup_toggles_title,
                t.setup_toggles_desc,
                |ui| {
                    egui::CollapsingHeader::new(egui::RichText::new(details).small())
                        .id_salt("newpc_toggles_details")
                        .show(ui, |ui| {
                            for (i, tg) in optimize::TOGGLES.iter().enumerate() {
                                let (title, why) = i18n::toggle_text(lang, tg.slug);
                                option_row(ui, &mut opt_toggles[i], title, why, None);
                            }
                        });
                },
            );

            explained_phase(
                ui,
                &mut self.newpc_drivers,
                t.setup_drivers_title,
                t.setup_drivers_desc,
                |_| {},
            );
            explained_phase(
                ui,
                &mut self.newpc_nvidia,
                t.setup_nvidia_title,
                t.setup_nvidia_desc,
                |_| {},
            );
            let oosu_auto = &mut self.opt_oosu_auto;
            explained_phase(
                ui,
                &mut self.newpc_oosu,
                t.setup_oosu_title,
                t.setup_oosu_desc,
                |ui| {
                    ui.radio_value(oosu_auto, true, t.oosu_mode_auto);
                    ui.radio_value(oosu_auto, false, t.oosu_mode_manual);
                },
            );
            explained_phase(
                ui,
                &mut self.newpc_apps,
                t.setup_apps_title,
                t.setup_apps_desc,
                |_| {},
            );
            explained_phase(
                ui,
                &mut self.newpc_update,
                t.setup_update_title,
                t.setup_update_desc,
                |_| {},
            );

            ui.add_space(12.0);
            ui.horizontal_wrapped(|ui| {
                if ui
                    .button(if lang == Lang::PtBr {
                        "Ver plano (sem instalar)"
                    } else {
                        "Preview setup (no installs)"
                    })
                    .clicked()
                {
                    self.spawn_newpc(true);
                }
                if ui
                    .button(if lang == Lang::PtBr {
                        "Repetir instalações com falha"
                    } else {
                        "Retry failed installs"
                    })
                    .clicked()
                {
                    self.open_update_review("RetryApps");
                }
                if ui
                    .button(if lang == Lang::PtBr {
                        "Relatórios e backups"
                    } else {
                        "Reports and backups"
                    })
                    .clicked()
                {
                    if let Ok(local) = std::env::var("LOCALAPPDATA") {
                        let _ = Command::new("explorer.exe")
                            .arg(std::path::Path::new(&local).join("Upkeep/Reports"))
                            .spawn();
                    }
                }
            });
            if ui
                .button(if lang == Lang::PtBr {
                    "Gerenciar continuação após reiniciar"
                } else {
                    "Manage restart continuation"
                })
                .clicked()
            {
                self.open_update_review("ManageResume");
            }
            let any = self.newpc_restore
                || self.newpc_sac_off
                || self.newpc_tweaks
                || self.newpc_toggles
                || self.newpc_drivers
                || self.newpc_nvidia
                || self.newpc_oosu
                || self.newpc_apps
                || self.newpc_update;
            let enabled = any && self.root.is_some();
            let button = egui::Button::new(
                egui::RichText::new(t.setup_run_cta)
                    .strong()
                    .size(18.0)
                    .color(theme::on_accent()),
            )
            .fill(if enabled {
                theme::accent_green()
            } else {
                theme::accent_green_dim()
            })
            .min_size(egui::vec2(ui.available_width(), 48.0));
            if ui.add_enabled(enabled, button).clicked() {
                self.spawn_newpc(false);
            }
            ui.label(
                egui::RichText::new(t.setup_console_note)
                    .small()
                    .color(theme::subtle_text()),
            );
            ui.add_space(16.0);
        });
    }

    /// "Optimize" page: the curated winutil tweak set plus registry
    /// preferences, each with a plain-language what/why, applied headless.
    fn draw_optimize_page(&mut self, ui: &mut egui::Ui) {
        let t = self.tr();
        let lang = self.lang;
        centered_column(ui, 820.0, |ui| {
            ui.add_space(14.0);
            ui.label(theme::page_title(t.optimize_title));
            ui.label(egui::RichText::new(t.optimize_subtitle).color(theme::subtle_text()));
            ui.add_space(6.0);
            ui.horizontal_wrapped(|ui| {
                if ui.button(t.bundle_select_all).clicked() {
                    self.opt_tweaks.iter_mut().for_each(|b| *b = true);
                    self.opt_toggles.iter_mut().for_each(|b| *b = true);
                    self.opt_oosu = false;
                }
                if ui.button(t.bundle_select_none).clicked() {
                    self.opt_tweaks.iter_mut().for_each(|b| *b = false);
                    self.opt_toggles.iter_mut().for_each(|b| *b = false);
                    self.opt_oosu = false;
                }
                if ui.button(t.optimize_reset_button).clicked() {
                    self.opt_tweaks = optimize::TWEAKS.iter().map(|t| t.default_on).collect();
                    self.opt_toggles = optimize::TOGGLES.iter().map(|t| t.default_on).collect();
                    self.opt_oosu = false;
                    self.opt_oosu_auto = true;
                }
            });
            ui.add_space(8.0);

            theme::card().show(ui, |ui| {
                ui.set_min_width(ui.available_width());
                ui.horizontal_wrapped(|ui| {
                    ui.strong(t.optimize_group_tweaks);
                    if ui.small_button(t.bundle_select_all).clicked() {
                        self.opt_tweaks.iter_mut().for_each(|b| *b = true);
                    }
                    if ui.small_button(t.bundle_select_none).clicked() {
                        self.opt_tweaks.iter_mut().for_each(|b| *b = false);
                    }
                });
                ui.add_space(4.0);
                let cols = option_grid_cols(ui.available_width());
                let col_w = option_grid_col_w(ui.available_width(), cols);
                egui::Grid::new("optimize_tweaks_grid")
                    .num_columns(cols)
                    .min_col_width(col_w)
                    .max_col_width(col_w)
                    .spacing([20.0, 8.0])
                    .show(ui, |ui| {
                        for (i, tw) in optimize::TWEAKS.iter().enumerate() {
                            let (title, why) = i18n::tweak_text(lang, tw.slug);
                            let badge = if tw.caution {
                                Some(t.optimize_caution_badge)
                            } else {
                                None
                            };
                            ui.vertical(|ui| {
                                option_row(ui, &mut self.opt_tweaks[i], title, why, badge);
                            });
                            if (i + 1) % cols == 0 {
                                ui.end_row();
                            }
                        }
                    });
            });

            ui.add_space(8.0);
            theme::card().show(ui, |ui| {
                ui.set_min_width(ui.available_width());
                ui.horizontal_wrapped(|ui| {
                    ui.strong(t.optimize_group_toggles);
                    if ui.small_button(t.bundle_select_all).clicked() {
                        self.opt_toggles.iter_mut().for_each(|b| *b = true);
                    }
                    if ui.small_button(t.bundle_select_none).clicked() {
                        self.opt_toggles.iter_mut().for_each(|b| *b = false);
                    }
                });
                ui.add_space(4.0);
                let cols = option_grid_cols(ui.available_width());
                let col_w = option_grid_col_w(ui.available_width(), cols);
                egui::Grid::new("optimize_toggles_grid")
                    .num_columns(cols)
                    .min_col_width(col_w)
                    .max_col_width(col_w)
                    .spacing([20.0, 8.0])
                    .show(ui, |ui| {
                        for (i, tg) in optimize::TOGGLES.iter().enumerate() {
                            let (title, why) = i18n::toggle_text(lang, tg.slug);
                            ui.vertical(|ui| {
                                option_row(ui, &mut self.opt_toggles[i], title, why, None);
                            });
                            if (i + 1) % cols == 0 {
                                ui.end_row();
                            }
                        }
                    });
            });

            ui.add_space(8.0);
            theme::card().show(ui, |ui| {
                ui.set_min_width(ui.available_width());
                option_row(
                    ui,
                    &mut self.opt_oosu,
                    t.optimize_oosu_include,
                    t.optimize_oosu_desc,
                    None,
                );
                ui.add_enabled_ui(self.opt_oosu, |ui| {
                    ui.indent("oosu_mode_opt", |ui| {
                        ui.radio_value(&mut self.opt_oosu_auto, true, t.oosu_mode_auto);
                        ui.radio_value(&mut self.opt_oosu_auto, false, t.oosu_mode_manual);
                    });
                });
            });

            ui.add_space(12.0);
            let any = self.opt_oosu
                || self.opt_tweaks.iter().any(|b| *b)
                || self.opt_toggles.iter().any(|b| *b);
            let enabled = any && self.root.is_some();
            let button = egui::Button::new(
                egui::RichText::new(t.optimize_apply_cta)
                    .strong()
                    .size(18.0)
                    .color(theme::on_accent()),
            )
            .fill(if enabled {
                theme::accent_green()
            } else {
                theme::accent_green_dim()
            })
            .min_size(egui::vec2(ui.available_width(), 48.0));
            if ui.add_enabled(enabled, button).clicked() {
                self.spawn_optimize();
            }
            ui.label(
                egui::RichText::new(t.setup_console_note)
                    .small()
                    .color(theme::subtle_text()),
            );
            ui.add_space(16.0);
        });
    }

    /// Writes the winutil config generated from the shared tweak selection
    /// into Logs\ and returns its path.
    fn write_optimize_config(&self, root: &Path) -> Result<PathBuf, String> {
        let cfg_dir = root.join("Logs");
        std::fs::create_dir_all(&cfg_dir).map_err(|e| format!("Could not create Logs dir: {e}"))?;
        let cfg = cfg_dir.join("winutil-optimize.json");
        std::fs::write(&cfg, optimize::winutil_config_json(&self.opt_tweaks))
            .map_err(|e| format!("Could not write winutil config: {e}"))?;
        Ok(cfg)
    }

    /// Adds the tweak/toggle arguments shared by both setup entry points:
    /// a generated `-WinutilConfig` (or `-SkipTweaks` when the phase is off
    /// or nothing is ticked) and the `-Toggles` slug list.
    fn push_selection_args(
        &self,
        cmd: &mut Command,
        root: &Path,
        tweaks_on: bool,
        toggles_on: bool,
    ) -> Result<(), String> {
        if tweaks_on && self.opt_tweaks.iter().any(|b| *b) {
            let cfg = self.write_optimize_config(root)?;
            cmd.arg("-WinutilConfig");
            cmd.arg(cfg);
        } else {
            cmd.arg("-SkipTweaks");
        }
        let toggles = if toggles_on {
            optimize::toggles_arg(&self.opt_toggles)
        } else {
            String::new()
        };
        if toggles.is_empty() {
            cmd.arg("-NoToggles");
        } else {
            cmd.args(["-Toggles", &toggles]);
        }
        Ok(())
    }

    /// Launches Setup-NewPC.ps1 for the New PC page's phase selection in a
    /// visible console (the script self-elevates via UAC). Tweaks/toggles
    /// use the granular selection shared with the Optimize page.
    fn spawn_newpc(&mut self, preview: bool) {
        let Some(root) = self.root.clone() else {
            return;
        };
        let script = root.join("Setup-NewPC.ps1");
        let mut cmd = Command::new("powershell.exe");
        cmd.args(["-NoProfile", "-ExecutionPolicy", "Bypass", "-File"]);
        cmd.arg(&script);
        if preview {
            cmd.arg("-DryRun");
        }
        if self.newpc_drivers {
            cmd.arg("-InstallDrivers");
        }
        if self.newpc_nvidia {
            cmd.arg("-InstallNvidia");
        }
        if !self.newpc_restore {
            cmd.arg("-SkipRestorePoint");
        }
        if self.newpc_sac_off {
            cmd.arg("-DisableSmartAppControl");
        }
        if !self.newpc_drivers {
            cmd.arg("-SkipDrivers");
        }
        if !self.newpc_apps {
            cmd.arg("-SkipApps");
        }
        if !self.newpc_update {
            cmd.arg("-SkipUpdate");
        }
        if self.newpc_oosu {
            cmd.args(["-Oosu", "-OosuMode"]);
            cmd.arg(if self.opt_oosu_auto { "auto" } else { "manual" });
        }
        if let Err(e) =
            self.push_selection_args(&mut cmd, &root, self.newpc_tweaks, self.newpc_toggles)
        {
            self.push_error(e);
            return;
        }
        #[cfg(windows)]
        cmd.creation_flags(engine::CREATE_NEW_CONSOLE);
        match cmd.spawn() {
            Ok(_) => self.push_log("[setup] New PC setup started in its own window.".to_string()),
            Err(e) => self.push_error(format!("Failed to start Setup-NewPC.ps1: {e}")),
        }
    }

    /// Launches Setup-NewPC.ps1 with only the tweak/toggle/OOSU phases, using
    /// a winutil config generated from the Optimize page's selection.
    fn spawn_optimize(&mut self) {
        let Some(root) = self.root.clone() else {
            return;
        };
        let script = root.join("Setup-NewPC.ps1");
        let mut cmd = Command::new("powershell.exe");
        cmd.args(["-NoProfile", "-ExecutionPolicy", "Bypass", "-File"]);
        cmd.arg(&script);
        cmd.args(["-SkipDrivers", "-SkipApps", "-SkipUpdate"]);
        if self.opt_oosu {
            cmd.args(["-Oosu", "-OosuMode"]);
            cmd.arg(if self.opt_oosu_auto { "auto" } else { "manual" });
        }
        if let Err(e) = self.push_selection_args(&mut cmd, &root, true, true) {
            self.push_error(e);
            return;
        }
        #[cfg(windows)]
        cmd.creation_flags(engine::CREATE_NEW_CONSOLE);
        match cmd.spawn() {
            Ok(_) => {
                self.push_log("[setup] Optimization run started in its own window.".to_string());
            }
            Err(e) => self.push_error(format!("Failed to start Setup-NewPC.ps1: {e}")),
        }
    }

    fn draw_pins_tab(&mut self, ui: &mut egui::Ui, ctx: &egui::Context) {
        let t = self.tr();
        ui.label(egui::RichText::new(t.pins_intro).weak());
        ui.add_space(6.0);

        egui::ScrollArea::vertical()
            .max_height(300.0)
            .show(ui, |ui| {
                egui_extras::TableBuilder::new(ui)
                    .striped(true)
                    .column(egui_extras::Column::remainder().at_least(200.0))
                    .column(egui_extras::Column::initial(122.0).at_least(84.0))
                    .column(egui_extras::Column::initial(72.0).at_least(52.0))
                    .header(20.0, |mut header| {
                        header.col(|ui| {
                            ui.strong(t.pins_col_package_id);
                        });
                        header.col(|ui| {
                            ui.strong(t.pins_col_manager);
                        });
                        header.col(|ui| {
                            ui.strong("");
                        });
                    })
                    .body(|mut body| {
                        let mut to_remove: Option<usize> = None;
                        for (i, pin) in self.pins.iter().enumerate() {
                            body.row(20.0, |mut row| {
                                row.col(|ui| {
                                    ui.label(&pin.id);
                                });
                                row.col(|ui| {
                                    ui.label(pin.manager.as_str());
                                });
                                row.col(|ui| {
                                    if ui.small_button(t.pins_delete).clicked() {
                                        to_remove = Some(i);
                                    }
                                });
                            });
                        }
                        if let Some(i) = to_remove {
                            self.pins.remove(i);
                            self.pin_save_msg = None;
                        }
                    });
            });

        ui.add_space(8.0);
        ui.horizontal_wrapped(|ui| {
            ui.label(t.pins_new_label);
            ui.text_edit_singleline(&mut self.new_pin_id);
            egui::ComboBox::from_id_salt("new_pin_manager")
                .selected_text(self.new_pin_manager.as_str())
                .show_ui(ui, |ui| {
                    ui.selectable_value(&mut self.new_pin_manager, Manager::Winget, "winget");
                    ui.selectable_value(&mut self.new_pin_manager, Manager::Choco, "choco");
                });
            if ui.button(t.pins_add).clicked() {
                let id = self.new_pin_id.trim().to_string();
                match pins::validate_pin_id(&id, self.new_pin_manager, &self.pins) {
                    Ok(()) => {
                        self.pins.push(PinEntry {
                            id,
                            manager: self.new_pin_manager,
                        });
                        self.new_pin_id.clear();
                        self.pin_error = None;
                        self.pin_save_msg = None;
                    }
                    Err(e) => self.pin_error = Some(e),
                }
            }
        });

        if let Some(err) = &self.pin_error {
            ui.colored_label(theme::status_error(), err);
        }

        // Pick from installed packages instead of typing the id by hand.
        ui.add_space(10.0);
        ui.horizontal_wrapped(|ui| {
            ui.label(egui::RichText::new(t.pins_detect_hint).weak());
            if ui
                .add_enabled(
                    !self.installed_loading,
                    egui::Button::new(t.pins_detect_button),
                )
                .clicked()
            {
                self.refresh_installed(ctx);
            }
            if self.installed_loading {
                ui.add(egui::Spinner::new().size(12.0));
                ui.label(egui::RichText::new(t.pins_detect_loading).small().weak());
            }
        });
        if !self.installed_apps.is_empty() {
            ui.horizontal_wrapped(|ui| {
                ui.label(t.filter_label);
                ui.text_edit_singleline(&mut self.pin_filter);
            });
            let filter = self.pin_filter.to_lowercase();
            let mut to_add: Option<(String, Manager)> = None;
            egui::ScrollArea::vertical()
                .id_salt("pin_picker_scroll")
                .max_height(220.0)
                .show(ui, |ui| {
                    for app in &self.installed_apps {
                        if !filter.is_empty()
                            && !app.id.to_lowercase().contains(&filter)
                            && !app.name.to_lowercase().contains(&filter)
                        {
                            continue;
                        }
                        let already = self.pins.iter().any(|p| {
                            p.manager == app.manager && p.id.eq_ignore_ascii_case(&app.id)
                        });
                        ui.horizontal_wrapped(|ui| {
                            if ui
                                .add_enabled(!already, egui::Button::new(t.pins_add).small())
                                .clicked()
                            {
                                to_add = Some((app.id.clone(), app.manager));
                            }
                            ui.label(&app.name);
                            ui.label(
                                egui::RichText::new(format!(
                                    "{} \u{b7} {}",
                                    app.id,
                                    app.manager.as_str()
                                ))
                                .small()
                                .color(theme::subtle_text()),
                            );
                        });
                    }
                });
            if let Some((id, manager)) = to_add {
                match pins::validate_pin_id(&id, manager, &self.pins) {
                    Ok(()) => {
                        self.pins.push(PinEntry { id, manager });
                        self.pin_error = None;
                        self.pin_save_msg = None;
                    }
                    Err(e) => self.pin_error = Some(e),
                }
            }
        }

        ui.add_space(8.0);
        if ui.button(t.pins_save).clicked() {
            self.save_pins();
        }
        if let Some(msg) = &self.pin_save_msg {
            ui.colored_label(theme::status_ok(), msg);
        }
    }

    fn draw_driver_store_tab(&mut self, ui: &mut egui::Ui, ctx: &egui::Context) {
        let t = self.tr();
        ui.label(egui::RichText::new(t.drivers_intro).weak());
        ui.add_space(6.0);
        ui.horizontal_wrapped(|ui| {
            if ui
                .add_enabled(!self.drivers_loading, egui::Button::new(t.drivers_refresh))
                .clicked()
            {
                self.refresh_drivers(ctx);
            }
            // Updating drivers belongs on the page about drivers, not only on
            // the Tools page. Same action as the Tools button.
            if ui.button(t.drivers_update_btn).clicked() {
                self.launch_sdio();
            }
            if self.drivers_loading {
                ui.add(egui::Spinner::new());
                ui.label(t.drivers_querying);
            }
            if let Some(err) = &self.drivers_error {
                ui.colored_label(theme::status_error(), err);
            }
        });
        ui.label(egui::RichText::new(t.drivers_update_hint).weak().small());
        ui.add_space(6.0);

        egui::ScrollArea::vertical()
            .auto_shrink([false, false])
            .show(ui, |ui| {
                egui_extras::TableBuilder::new(ui)
                    .striped(true)
                    .column(egui_extras::Column::initial(180.0).at_least(120.0))
                    .column(egui_extras::Column::initial(140.0).at_least(100.0))
                    .column(egui_extras::Column::remainder().at_least(140.0))
                    .column(egui_extras::Column::initial(100.0).at_least(80.0))
                    .header(20.0, |mut header| {
                        header.col(|ui| {
                            ui.strong(t.drivers_col_published_name);
                        });
                        header.col(|ui| {
                            ui.strong(t.drivers_col_class);
                        });
                        header.col(|ui| {
                            ui.strong(t.drivers_col_version);
                        });
                        header.col(|ui| {
                            ui.strong(t.drivers_col_date);
                        });
                    })
                    .body(|body| {
                        let drivers = &self.drivers;
                        body.rows(20.0, drivers.len(), |mut row| {
                            let d = &drivers[row.index()];
                            row.col(|ui| {
                                ui.label(&d.published_name);
                            });
                            row.col(|ui| {
                                ui.label(&d.class_name);
                            });
                            row.col(|ui| {
                                ui.label(&d.driver_version);
                            });
                            row.col(|ui| {
                                ui.label(&d.driver_date);
                            });
                        });
                    });
            });
    }

    fn draw_services_section(&mut self, ui: &mut egui::Ui, ctx: &egui::Context) {
        let t = self.tr();
        if !self.services_fetched {
            self.refresh_services(ctx);
        }
        ui.label(egui::RichText::new(t.services_intro).weak());
        ui.add_space(4.0);
        ui.horizontal(|ui| {
            if ui
                .add_enabled(!self.services_loading, egui::Button::new(t.drivers_refresh))
                .clicked()
            {
                self.refresh_services(ctx);
            }
            if ui.button(t.services_open_console).clicked() {
                open_windows_target("services.msc");
            }
            if self.services_loading {
                ui.add(egui::Spinner::new());
                ui.label(t.services_loading);
            }
            if let Some(err) = &self.services_error {
                ui.colored_label(theme::status_error(), err);
            }
            ui.label(t.filter_label);
            ui.text_edit_singleline(&mut self.services_filter);
        });
        ui.add_space(6.0);

        let show_advanced = self.system_show_advanced;
        // For services, "protected" = marked keep OR not in the KB at all:
        // unidentified services are mostly core Windows plumbing, exactly
        // what a non-expert should not be toggling.
        let is_protected = |s: &ServiceEntry| {
            !matches!(
                advice::service_advice(&s.name, &s.display_name).map(|e| e.advice),
                Some(Advice::Optional) | Some(Advice::SafeOff)
            )
        };
        let hidden_count = if show_advanced {
            0
        } else {
            self.services.iter().filter(|s| is_protected(s)).count()
        };
        if hidden_count > 0 {
            ui.label(
                egui::RichText::new(i18n::hidden_items(self.lang, hidden_count))
                    .small()
                    .color(theme::subtle_text()),
            );
        }
        let filter = self.services_filter.to_lowercase();
        let mut rows: Vec<(ServiceEntry, Option<f64>)> = self
            .services
            .iter()
            .filter(|s| show_advanced || !is_protected(s))
            .filter(|s| {
                filter.is_empty()
                    || s.name.to_lowercase().contains(&filter)
                    || s.display_name.to_lowercase().contains(&filter)
            })
            .map(|s| {
                let secs = system::boot_time_for(&self.boot_times, &s.display_name)
                    .or_else(|| system::boot_time_for(&self.boot_times, &s.name));
                (s.clone(), secs)
            })
            .collect();
        let mut sort = self.services_sort;
        rows.sort_by(|(a, ta), (b, tb)| {
            let ord = match sort.field {
                SortField::Display => a
                    .display_name
                    .to_lowercase()
                    .cmp(&b.display_name.to_lowercase()),
                SortField::Advice => {
                    advice_sort_rank(advice::service_advice(&a.name, &a.display_name)).cmp(
                        &advice_sort_rank(advice::service_advice(&b.name, &b.display_name)),
                    )
                }
                SortField::Status => a.state.cmp(&b.state),
                SortField::StartMode => a.start_mode.cmp(&b.start_mode),
                SortField::Time => cmp_time(*ta, *tb),
                _ => std::cmp::Ordering::Equal,
            }
            .then_with(|| a.name.to_lowercase().cmp(&b.name.to_lowercase()));
            if sort.asc {
                ord
            } else {
                ord.reverse()
            }
        });
        let lang = self.lang;
        let busy = self.service_busy.clone();
        let mut change: Option<(String, &'static str)> = None;

        egui::ScrollArea::vertical()
            .auto_shrink([false, false])
            .show(ui, |ui| {
                egui_extras::TableBuilder::new(ui)
                    .striped(true)
                    .column(egui_extras::Column::initial(240.0).at_least(150.0))
                    .column(egui_extras::Column::remainder().at_least(200.0))
                    .column(egui_extras::Column::initial(148.0).at_least(96.0))
                    .column(egui_extras::Column::initial(70.0).at_least(52.0))
                    .column(egui_extras::Column::initial(90.0).at_least(70.0))
                    .column(egui_extras::Column::initial(130.0).at_least(120.0))
                    .header(20.0, |mut header| {
                        header.col(|ui| {
                            sort_header(ui, t.services_col_display, SortField::Display, &mut sort);
                        });
                        header.col(|ui| {
                            ui.strong(t.what_col);
                        });
                        header.col(|ui| {
                            sort_header(ui, t.advice_col, SortField::Advice, &mut sort);
                        });
                        header.col(|ui| {
                            sort_header(ui, t.time_col, SortField::Time, &mut sort);
                        });
                        header.col(|ui| {
                            sort_header(ui, t.services_col_state, SortField::Status, &mut sort);
                        });
                        header.col(|ui| {
                            sort_header(ui, t.services_col_start, SortField::StartMode, &mut sort);
                        });
                    })
                    .body(|body| {
                        body.rows(22.0, rows.len(), |mut row| {
                            let (s, secs) = &rows[row.index()];
                            row.col(|ui| {
                                ui.add(egui::Label::new(&s.display_name).truncate())
                                    .on_hover_text(format!(
                                        "{} ({})\n\n{}",
                                        s.display_name, s.name, s.description
                                    ));
                            });
                            row.col(|ui| {
                                // Curated note when known, else Windows' own
                                // (localized) service description.
                                let what = match advice::service_advice(&s.name, &s.display_name) {
                                    Some(e) => e.note(lang).to_string(),
                                    None => s.description.clone(),
                                };
                                ui.add(
                                    egui::Label::new(
                                        egui::RichText::new(&what)
                                            .small()
                                            .color(theme::subtle_text()),
                                    )
                                    .truncate(),
                                )
                                .on_hover_text(
                                    if s.description.is_empty() {
                                        what.clone()
                                    } else {
                                        format!("{what}\n\n{}", s.description)
                                    },
                                );
                            });
                            row.col(|ui| {
                                advice_badge(
                                    ui,
                                    t,
                                    lang,
                                    advice::service_advice(&s.name, &s.display_name),
                                );
                            });
                            row.col(|ui| {
                                time_cell(ui, *secs);
                            });
                            row.col(|ui| {
                                let color = if s.state.eq_ignore_ascii_case("running") {
                                    theme::status_ok()
                                } else {
                                    theme::subtle_text()
                                };
                                ui.colored_label(color, &s.state);
                            });
                            row.col(|ui| {
                                let this_busy = busy.as_deref() == Some(s.name.as_str());
                                ui.add_enabled_ui(busy.is_none(), |ui| {
                                    let label = if this_busy { "..." } else { &s.start_mode };
                                    egui::ComboBox::from_id_salt(format!("svc_{}", s.name))
                                        .selected_text(label)
                                        .width(110.0)
                                        .show_ui(ui, |ui| {
                                            for (mode, shown) in [
                                                ("Automatic", "Auto"),
                                                ("Manual", "Manual"),
                                                ("Disabled", "Disabled"),
                                            ] {
                                                let is = s.start_mode.eq_ignore_ascii_case(shown)
                                                    || s.start_mode.eq_ignore_ascii_case(mode);
                                                if ui.selectable_label(is, shown).clicked() && !is {
                                                    change = Some((s.name.clone(), mode));
                                                }
                                            }
                                        });
                                });
                            });
                        });
                    });
            });

        self.services_sort = sort;

        if let Some((name, mode)) = change {
            self.spawn_set_service(ctx, name, mode);
        }
    }

    fn draw_startup_section(&mut self, ui: &mut egui::Ui, ctx: &egui::Context) {
        let t = self.tr();
        if !self.autostart_fetched {
            self.refresh_startup(ctx);
        }
        ui.label(egui::RichText::new(t.startup_intro).weak());
        ui.add_space(4.0);
        ui.horizontal(|ui| {
            if ui
                .add_enabled(
                    !self.autostart_loading,
                    egui::Button::new(t.drivers_refresh),
                )
                .clicked()
            {
                self.refresh_startup(ctx);
            }
            if ui.button(t.startup_open_settings).clicked() {
                open_windows_target("ms-settings:startupapps");
            }
            let safe_off: Vec<StartupEntry> = self
                .autostart_entries
                .iter()
                .filter(|s| {
                    s.enabled
                        && s.can_toggle()
                        && matches!(
                            advice::startup_advice(&s.name, &s.command).map(|e| e.advice),
                            Some(Advice::SafeOff)
                        )
                })
                .cloned()
                .collect();
            if !safe_off.is_empty()
                && ui
                    .add_enabled(
                        self.autostart_busy.is_none(),
                        egui::Button::new(i18n::bulk_off_button(self.lang, safe_off.len())),
                    )
                    .on_hover_text(t.bulk_off_hover)
                    .clicked()
            {
                self.bulk_off = Some(BulkOff::Startup(safe_off));
            }
            if self.autostart_loading {
                ui.add(egui::Spinner::new());
                ui.label(t.startup_loading);
            }
            if let Some(err) = &self.autostart_error {
                ui.colored_label(theme::status_error(), err);
            }
            ui.label(t.filter_label);
            ui.text_edit_singleline(&mut self.autostart_filter);
        });
        ui.add_space(6.0);

        let lang = self.lang;
        let show_advanced = self.system_show_advanced;
        let is_protected = |s: &StartupEntry| {
            matches!(
                advice::startup_advice(&s.name, &s.command).map(|e| e.advice),
                Some(Advice::Keep)
            )
        };
        let hidden_count = if show_advanced {
            0
        } else {
            self.autostart_entries
                .iter()
                .filter(|s| is_protected(s))
                .count()
        };
        if hidden_count > 0 {
            ui.label(
                egui::RichText::new(i18n::hidden_items(lang, hidden_count))
                    .small()
                    .color(theme::subtle_text()),
            );
        }
        let filter = self.autostart_filter.to_lowercase();
        let mut rows: Vec<(StartupEntry, Option<f64>)> = self
            .autostart_entries
            .iter()
            .filter(|s| show_advanced || !is_protected(s))
            .filter(|s| {
                filter.is_empty()
                    || s.name.to_lowercase().contains(&filter)
                    || s.command.to_lowercase().contains(&filter)
            })
            .map(|s| {
                let secs = system::boot_time_for(&self.boot_times, &s.name);
                (s.clone(), secs)
            })
            .collect();
        let mut sort = self.autostart_sort;
        rows.sort_by(|(a, ta), (b, tb)| {
            let ord = match sort.field {
                // asc = enabled first ("On" on top).
                SortField::Status => b.enabled.cmp(&a.enabled),
                SortField::Advice => advice_sort_rank(advice::startup_advice(&a.name, &a.command))
                    .cmp(&advice_sort_rank(advice::startup_advice(
                        &b.name, &b.command,
                    ))),
                SortField::Time => cmp_time(*ta, *tb),
                _ => std::cmp::Ordering::Equal,
            }
            .then_with(|| a.name.to_lowercase().cmp(&b.name.to_lowercase()));
            if sort.asc {
                ord
            } else {
                ord.reverse()
            }
        });
        let busy = self.autostart_busy.clone();
        let kept = self.startup_choices.clone();
        let mut toggle: Option<StartupEntry> = None;

        egui::ScrollArea::vertical()
            .auto_shrink([false, false])
            .show(ui, |ui| {
                egui_extras::TableBuilder::new(ui)
                    .striped(true)
                    .column(egui_extras::Column::initial(108.0).at_least(72.0))
                    .column(egui_extras::Column::initial(148.0).at_least(96.0))
                    .column(egui_extras::Column::initial(70.0).at_least(52.0))
                    .column(egui_extras::Column::initial(200.0).at_least(120.0))
                    .column(egui_extras::Column::remainder().at_least(220.0))
                    .header(20.0, |mut header| {
                        header.col(|ui| {
                            sort_header(ui, t.startup_col_enabled, SortField::Status, &mut sort);
                        });
                        header.col(|ui| {
                            sort_header(ui, t.advice_col, SortField::Advice, &mut sort);
                        });
                        header.col(|ui| {
                            sort_header(ui, t.time_col, SortField::Time, &mut sort);
                        });
                        header.col(|ui| {
                            sort_header(ui, t.startup_col_name, SortField::Name, &mut sort);
                        });
                        header.col(|ui| {
                            ui.strong(t.what_col);
                        });
                    })
                    .body(|body| {
                        body.rows(24.0, rows.len(), |mut row| {
                            let (s, secs) = &rows[row.index()];
                            row.col(|ui| {
                                if !s.can_toggle() {
                                    ui.label(
                                        egui::RichText::new(t.startup_once_label)
                                            .small()
                                            .color(theme::subtle_text()),
                                    )
                                    .on_hover_text(t.startup_once_hover);
                                    return;
                                }
                                let this_busy = busy.as_deref() == Some(s.name.as_str());
                                let label = if s.enabled {
                                    t.startup_on
                                } else {
                                    t.startup_off
                                };
                                let button = Switch {
                                    on: s.enabled,
                                    busy: this_busy,
                                    label,
                                };
                                let hover = if !s.enabled && kept.keeps_startup(s) {
                                    t.kept_off_hover
                                } else {
                                    t.startup_toggle_hover
                                };
                                if ui
                                    .add_enabled(busy.is_none(), button)
                                    .on_hover_text(hover)
                                    .clicked()
                                {
                                    toggle = Some(s.clone());
                                }
                            });
                            row.col(|ui| {
                                advice_badge(
                                    ui,
                                    t,
                                    lang,
                                    advice::startup_advice(&s.name, &s.command),
                                );
                            });
                            row.col(|ui| {
                                time_cell(ui, *secs);
                            });
                            row.col(|ui| {
                                let text = if s.enabled {
                                    egui::RichText::new(&s.name)
                                } else {
                                    egui::RichText::new(&s.name).color(theme::subtle_text())
                                };
                                ui.add(egui::Label::new(text).truncate())
                                    .on_hover_text(&s.location);
                            });
                            row.col(|ui| {
                                // Curated note when known, otherwise say what
                                // program it launches; full command on hover.
                                let what = match advice::startup_advice(&s.name, &s.command) {
                                    Some(e) => e.note(lang).to_string(),
                                    None => {
                                        i18n::runs_at_signin(lang, &system::exe_name(&s.command))
                                    }
                                };
                                ui.add(
                                    egui::Label::new(
                                        egui::RichText::new(&what)
                                            .small()
                                            .color(theme::subtle_text()),
                                    )
                                    .truncate(),
                                )
                                .on_hover_text(format!("{what}\n\n{}", s.command));
                            });
                        });
                    });
            });
        self.autostart_sort = sort;

        if let Some(entry) = toggle {
            self.spawn_toggle_startup(ctx, entry);
        }
    }

    /// Generates StartupReport.md (Export-StartupReport.ps1) hidden in the
    /// background and opens it when done.
    fn spawn_export_report(&mut self) {
        let Some(root) = self.root.clone() else {
            return;
        };
        let script = root.join("Export-StartupReport.ps1");
        let mut cmd = Command::new("powershell.exe");
        cmd.args(["-NoProfile", "-ExecutionPolicy", "Bypass", "-File"]);
        cmd.arg(&script);
        cmd.arg("-Open");
        #[cfg(windows)]
        cmd.creation_flags(0x0800_0000); // CREATE_NO_WINDOW
        match cmd.spawn() {
            Ok(_) => self.push_log(
                "[system] Generating StartupReport.md - it will open when ready.".to_string(),
            ),
            Err(e) => self.push_error(format!("Failed to start report export: {e}")),
        }
    }

    /// Applies a startup on/off toggle in the background, then re-queries
    /// the list so the UI reflects reality rather than an assumption.
    fn spawn_toggle_startup(&mut self, ctx: &egui::Context, entry: StartupEntry) {
        self.autostart_busy = Some(entry.name.clone());
        let tx = self.tx.clone();
        let ctx = ctx.clone();
        std::thread::spawn(move || {
            let enable = !entry.enabled;
            match system::set_startup_enabled(&entry.approved_key, &entry.approved_name, enable) {
                Ok(()) => {
                    if let Err(e) = crate::choices::update(|c| c.set_startup(&entry, enable)) {
                        let _ = tx.send(AppEvent::Error(e));
                    }
                }
                Err(e) => {
                    let _ = tx.send(AppEvent::Error(format!(
                        "Startup toggle '{}' failed: {e}",
                        entry.name
                    )));
                }
            }
            let list = system::query_startup(Duration::from_secs(60));
            let _ = tx.send(AppEvent::StartupList(list));
            ctx.request_repaint();
        });
    }

    /// Turns off every item of a confirmed "safe to turn off" list, records
    /// each one as kept off, then re-queries that tab.
    fn spawn_bulk_off(&mut self, ctx: &egui::Context, bulk: BulkOff) {
        let tx = self.tx.clone();
        let ctx = ctx.clone();
        match &bulk {
            BulkOff::Startup(_) => self.autostart_busy = Some(String::new()),
            BulkOff::Tasks(_) => self.tasks_busy = Some(String::new()),
        }
        std::thread::spawn(move || {
            match bulk {
                BulkOff::Startup(items) => {
                    for entry in items {
                        match system::set_startup_enabled(
                            &entry.approved_key,
                            &entry.approved_name,
                            false,
                        ) {
                            Ok(()) => {
                                if let Err(e) =
                                    crate::choices::update(|c| c.set_startup(&entry, false))
                                {
                                    let _ = tx.send(AppEvent::Error(e));
                                }
                            }
                            Err(e) => {
                                let _ = tx.send(AppEvent::Error(format!(
                                    "Startup toggle '{}' failed: {e}",
                                    entry.name
                                )));
                            }
                        }
                    }
                    let _ = tx.send(AppEvent::StartupList(system::query_startup(
                        Duration::from_secs(60),
                    )));
                }
                BulkOff::Tasks(items) => {
                    for entry in items {
                        match system::set_task_enabled(&entry.path, &entry.name, false) {
                            Ok(()) => {
                                if let Err(e) =
                                    crate::choices::update(|c| c.set_task(&entry, false))
                                {
                                    let _ = tx.send(AppEvent::Error(e));
                                }
                            }
                            Err(e) => {
                                let _ = tx.send(AppEvent::Error(format!(
                                    "Task toggle '{}' failed: {e}",
                                    entry.name
                                )));
                            }
                        }
                    }
                    let _ = tx.send(AppEvent::TaskList(system::query_tasks(
                        Duration::from_secs(90),
                    )));
                }
            }
            ctx.request_repaint();
        });
    }

    /// The confirmation window for "Turn off all safe-to-turn-off".
    fn draw_bulk_off_dialog(&mut self, ctx: &egui::Context) {
        let Some(bulk) = &self.bulk_off else {
            return;
        };
        let t = self.tr();
        let names: Vec<String> = match bulk {
            BulkOff::Startup(items) => items.iter().map(|e| e.name.clone()).collect(),
            BulkOff::Tasks(items) => items.iter().map(|e| e.name.clone()).collect(),
        };
        let mut confirm = false;
        let mut cancel = false;
        egui::Window::new(t.bulk_off_title)
            .collapsible(false)
            .resizable(false)
            .anchor(egui::Align2::CENTER_CENTER, egui::vec2(0.0, 0.0))
            .show(ctx, |ui| {
                ui.set_max_width(520.0);
                ui.label(t.bulk_off_intro);
                ui.add_space(6.0);
                egui::ScrollArea::vertical()
                    .max_height(260.0)
                    .show(ui, |ui| {
                        for n in &names {
                            ui.label(format!("\u{2022} {n}"));
                        }
                    });
                ui.add_space(8.0);
                ui.horizontal(|ui| {
                    if ui
                        .button(egui::RichText::new(t.bulk_off_confirm).strong())
                        .clicked()
                    {
                        confirm = true;
                    }
                    if ui.button(t.bundle_cancel).clicked() {
                        cancel = true;
                    }
                });
            });
        if confirm {
            if let Some(b) = self.bulk_off.take() {
                self.spawn_bulk_off(ctx, b);
            }
        } else if cancel {
            self.bulk_off = None;
        }
    }

    /// Changes a service's start type in the background, then re-queries.
    fn spawn_set_service(&mut self, ctx: &egui::Context, name: String, mode: &'static str) {
        self.service_busy = Some(name.clone());
        let tx = self.tx.clone();
        let ctx = ctx.clone();
        std::thread::spawn(move || {
            match system::set_service_start_mode(&name, mode) {
                Ok(()) => {
                    if let Err(e) = crate::choices::update(|c| c.set_service(&name, mode)) {
                        let _ = tx.send(AppEvent::Error(e));
                    }
                }
                Err(e) => {
                    let _ = tx.send(AppEvent::Error(format!(
                        "Set-Service '{name}' -> {mode} failed: {e}"
                    )));
                }
            }
            let list = system::query_services(Duration::from_secs(60));
            let _ = tx.send(AppEvent::ServiceList(list));
            ctx.request_repaint();
        });
    }

    /// Closing the window stops the run (`on_exit` tree-kills it), which also
    /// cuts off whatever installer is mid-flight. Hold the close and ask.
    fn intercept_close(&mut self, ctx: &egui::Context) {
        if ctx.input(|i| i.viewport().close_requested()) && self.is_running && !self.close_confirmed
        {
            ctx.send_viewport_cmd(egui::ViewportCommand::CancelClose);
            self.show_close_confirm = true;
        }
    }

    fn draw_close_dialog(&mut self, ctx: &egui::Context) {
        if !self.show_close_confirm {
            return;
        }
        if !self.is_running {
            self.show_close_confirm = false;
            return;
        }
        let t = self.tr();
        let mut stop_and_close = false;
        let mut keep = false;
        let response = egui::Modal::new(egui::Id::new("close_confirmation")).show(ctx, |ui| {
            ui.heading(t.close_dialog_title);
            ui.label(t.close_dialog_body);
            ui.add_space(8.0);
            ui.horizontal(|ui| {
                if ui.button(t.close_dialog_keep).clicked() {
                    keep = true;
                }
                if ui.button(t.close_dialog_stop).clicked() {
                    stop_and_close = true;
                }
            });
        });
        if stop_and_close {
            self.show_close_confirm = false;
            self.close_confirmed = true;
            ctx.send_viewport_cmd(egui::ViewportCommand::Close);
        } else if keep || response.should_close() {
            self.show_close_confirm = false;
        }
    }

    fn draw_reboot_dialog(&mut self, ctx: &egui::Context) {
        if !self.show_reboot_confirm {
            return;
        }
        let t = self.tr();
        let mut proceed = false;
        let mut cancel = false;
        let response = egui::Modal::new(egui::Id::new("reboot_confirmation")).show(ctx, |ui| {
            ui.heading(t.reboot_dialog_title);
            ui.label(t.reboot_dialog_body);
            ui.add_space(8.0);
            ui.horizontal(|ui| {
                if ui.button(t.reboot_dialog_proceed).clicked() {
                    proceed = true;
                }
                if ui.button(t.reboot_dialog_cancel).clicked() {
                    cancel = true;
                }
            });
        });
        if proceed {
            self.show_reboot_confirm = false;
            self.start_run(ctx, true);
        } else if cancel || response.should_close() {
            self.show_reboot_confirm = false;
            self.selected_update_ids = None;
        }
    }

    fn draw_nvclean_help(&mut self, ctx: &egui::Context) {
        if !self.nvclean_help_open {
            return;
        }
        let t = self.tr();
        let mut open = true;
        let mut launch = false;
        egui::Window::new(t.nvclean_help_title)
            .collapsible(false)
            .resizable(false)
            .open(&mut open)
            .show(ctx, |ui| {
                ui.label(t.nvclean_help_intro);
                ui.add_space(6.0);
                ui.label(t.nvclean_help_step1);
                ui.label(t.nvclean_help_step2);
                ui.label(t.nvclean_help_step3);
                ui.label(t.nvclean_help_step4);
                ui.label(t.nvclean_help_step5);
                ui.label(t.nvclean_help_step6);
                ui.add_space(8.0);
                if ui.button(t.nvclean_help_open_now).clicked() {
                    launch = true;
                }
            });
        if launch {
            let path = self.settings.nvclean_path.clone();
            if path.is_empty() || !Path::new(&path).is_file() {
                self.push_error("NVCleanPath is not configured or the file does not exist.");
            } else if let Err(e) = spawn_detached(Path::new(&path), &[]) {
                self.push_error(format!("Failed to launch NVCleanstall: {e}"));
            }
            self.nvclean_help_open = false;
        } else if !open {
            self.nvclean_help_open = false;
        }
    }
}

/// Does a raw summary value from the engine mean "this went fine"?
///
/// Shared by `finalize_categories` (status chips, banner, toast) and the
/// Summary tab, which used to test `== "ok"` on its own. The engine emits
/// qualified values like `ok - some steps failed, see log (exit 1)` when a
/// single topgrade step failed, and the two rules disagreeing meant the same
/// run showed a green chip and a red Summary row at the same time.
fn summary_value_is_ok(v: &str) -> bool {
    let v = v.trim().to_lowercase();
    v == "ok"
        || v.starts_with("ok ")
        || v.starts_with("ok-")
        || matches!(v.as_str(), "reinstalled" | "checked")
}

/// Values meaning "this step didn't run", as opposed to succeeded or failed.
fn summary_value_is_skipped(v: &str) -> bool {
    // The engine adds the reason: "skipped - topgrade unavailable, ...".
    let v = v.trim().to_lowercase();
    v.starts_with("skipped") || matches!(v.as_str(), "n/a" | "not installed")
}

/// Neither a failure: `benign` in the old `finalize_categories` sense.
fn summary_value_is_benign(v: &str) -> bool {
    summary_value_is_ok(v) || summary_value_is_skipped(v)
}

/// A page/section tab. The selected one gets a solid accent pill with
/// on-accent text.
///
/// It used to draw accent-GREEN text over `Button::selectable`'s highlight,
/// which is filled from `visuals.selection.bg_fill` -- also green. Green on
/// green left the label of the *currently open* tab almost unreadable in both
/// themes, which is the one label that most needs to be legible.
/// Build of Windows 11 26H2. Must match `-TargetBuild` in
/// steps/Invoke-FeatureUpdate.ps1, which skips the upgrade at or above it.
const FEATURE_TARGET_BUILD: u32 = 26300;

/// True when this PC already runs the feature-update target or later, so
/// the 26H2 option is neither shown nor ticked.
fn windows_at_feature_target() -> bool {
    theme::windows_build().is_some_and(|b| b >= FEATURE_TARGET_BUILD)
}

/// Whether the 26H2 step starts ticked: it needs administrator rights and
/// a PC that isn't on 26H2 yet.
fn feature_update_offered() -> bool {
    !crate::USER_MODE && !windows_at_feature_target()
}

/// One full-width option: a checkbox, a semibold name with a one-line
/// explanation under it, and an optional risk tag (amber, outlined) at the
/// right. The name and explanation toggle the box too.
fn source_row(ui: &mut egui::Ui, checked: &mut bool, title: &str, desc: &str, tag: Option<&str>) {
    egui::Frame::new()
        .fill(theme::card_bg())
        .corner_radius(egui::CornerRadius::same(8))
        .inner_margin(egui::Margin::symmetric(14, 8))
        .show(ui, |ui| {
            ui.set_width(ui.available_width());
            ui.with_layout(egui::Layout::left_to_right(egui::Align::Center), |ui| {
                ui.checkbox(checked, "");
                let tag_w = if tag.is_some() { 150.0 } else { 0.0 };
                let mut toggle = false;
                ui.allocate_ui_with_layout(
                    egui::vec2((ui.available_width() - tag_w).max(120.0), 0.0),
                    egui::Layout::top_down(egui::Align::Min),
                    |ui| {
                        ui.spacing_mut().item_spacing.y = 2.0;
                        let a = ui.add(
                            egui::Label::new(theme::label_strong(title))
                                .wrap()
                                .sense(egui::Sense::click()),
                        );
                        let b = ui.add(
                            egui::Label::new(
                                egui::RichText::new(desc)
                                    .small()
                                    .color(theme::subtle_text()),
                            )
                            .wrap()
                            .sense(egui::Sense::click()),
                        );
                        toggle = a.clicked() || b.clicked();
                    },
                );
                if toggle && ui.is_enabled() {
                    *checked = !*checked;
                }
                if let Some(tag) = tag {
                    ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                        ui.add(
                            egui::Button::new(
                                egui::RichText::new(tag).small().color(theme::warn_amber()),
                            )
                            .fill(egui::Color32::TRANSPARENT)
                            .stroke(egui::Stroke::new(1.0_f32, theme::warn_amber()))
                            .corner_radius(egui::CornerRadius::same(12))
                            .min_size(egui::vec2(0.0, 26.0))
                            .sense(egui::Sense::hover()),
                        );
                    });
                }
            });
        });
    ui.add_space(2.0);
}

/// An on/off switch with its state written beside it ("On" / "Off"), so the
/// state does not rest on color alone. While a change is in flight it shows
/// "..." and draws the knob in the middle.
struct Switch<'a> {
    on: bool,
    busy: bool,
    label: &'a str,
}

impl egui::Widget for Switch<'_> {
    fn ui(self, ui: &mut egui::Ui) -> egui::Response {
        let label = if self.busy { "..." } else { self.label };
        let galley = egui::WidgetText::from(egui::RichText::new(label).small()).into_galley(
            ui,
            Some(egui::TextWrapMode::Extend),
            f32::INFINITY,
            egui::TextStyle::Body,
        );
        let track = egui::vec2(34.0, 18.0);
        let size = egui::vec2(track.x + 8.0 + galley.size().x.max(26.0), track.y.max(20.0));
        let (rect, resp) = ui.allocate_exact_size(size, egui::Sense::click());
        if ui.is_rect_visible(rect) {
            let enabled = ui.is_enabled();
            let track_rect = egui::Rect::from_min_size(
                egui::pos2(rect.left(), rect.center().y - track.y / 2.0),
                track,
            );
            let (fill, knob) = if self.on && !self.busy {
                (theme::accent_green(), theme::on_accent())
            } else {
                (theme::surface_hi(), theme::text_strong())
            };
            let fill = if enabled {
                fill
            } else {
                fill.gamma_multiply(0.5)
            };
            let painter = ui.painter();
            painter.rect(
                track_rect,
                egui::CornerRadius::same(9),
                fill,
                egui::Stroke::new(1.0_f32, if self.on { fill } else { theme::card_stroke() }),
                egui::StrokeKind::Inside,
            );
            let t = if self.busy {
                0.5
            } else {
                ui.ctx().animate_bool(resp.id, self.on)
            };
            let x = egui::lerp(track_rect.left() + 9.0..=track_rect.right() - 9.0, t);
            painter.circle_filled(egui::pos2(x, track_rect.center().y), 6.5, knob);
            if resp.has_focus() {
                painter.rect_stroke(
                    track_rect.expand(2.0),
                    egui::CornerRadius::same(11),
                    egui::Stroke::new(1.5_f32, theme::text_strong()),
                    egui::StrokeKind::Outside,
                );
            }
            painter.galley(
                egui::pos2(
                    track_rect.right() + 8.0,
                    rect.center().y - galley.size().y / 2.0,
                ),
                galley,
                theme::subtle_text(),
            );
        }
        resp.widget_info(|| {
            egui::WidgetInfo::selected(egui::WidgetType::Checkbox, ui.is_enabled(), self.on, label)
        });
        resp.on_hover_cursor(egui::CursorIcon::PointingHand)
    }
}

/// A tab: plain text, the selected one in the strong color, semibold and
/// underlined. Green is kept for the main action, so tabs don't use it.
fn tab_button(ui: &mut egui::Ui, selected: bool, label: &str, size: f32) -> egui::Response {
    let text = if selected {
        egui::RichText::new(label)
            .font(theme::semibold(size))
            .color(theme::text_strong())
    } else {
        egui::RichText::new(label)
            .size(size)
            .color(theme::subtle_text())
    };
    let resp = ui.add(
        egui::Button::new(text)
            .frame(false)
            .min_size(egui::vec2(0.0, 40.0)),
    );
    let resp = resp.on_hover_cursor(egui::CursorIcon::PointingHand);
    if selected || resp.hovered() {
        let r = resp.rect;
        let color = if selected {
            theme::text_strong()
        } else {
            theme::card_stroke()
        };
        ui.painter().line_segment(
            [
                egui::pos2(r.left() + 4.0, r.bottom()),
                egui::pos2(r.right() - 4.0, r.bottom()),
            ],
            egui::Stroke::new(2.0_f32, color),
        );
    }
    ui.add_space(2.0);
    resp
}

/// Advice for a scheduled task.
///
/// A task is identifiable by the executable it runs OR by its folder path,
/// and `STARTUP_KB` holds patterns keyed off both. The command is tried
/// first because it is the more specific of the two.
///
/// Deliberately two calls rather than one against `"{path} {command}"`:
/// `startup_advice` matches patterns against the whole joined string, so a
/// concatenation lets a pattern match across the boundary between the two
/// fields and report advice for something neither field actually says.
fn task_advice(task: &TaskEntry) -> Option<&'static advice::AdviceEntry> {
    advice::startup_advice(&task.name, &task.command)
        .or_else(|| advice::startup_advice(&task.name, &task.path))
}

fn extract_tag(line: &str) -> (Option<&str>, bool) {
    let trimmed = line.trim_start();
    if let Some(rest) = trimmed.strip_prefix('[') {
        if let Some(end) = rest.find(']') {
            let tag = &rest[..end];
            let is_warn = theme::is_warning_tag(tag);
            return (Some(tag), is_warn);
        }
    }
    (None, false)
}

fn format_duration(d: Duration) -> String {
    let total = d.as_secs();
    format!(
        "{:02}:{:02}:{:02}",
        total / 3600,
        (total % 3600) / 60,
        total % 60
    )
}

/// One setup-phase card on the New PC page: checkbox, title, plain-language
/// description, plus optional extra content (e.g. a collapsible detail list).
/// The WHOLE card is a click target (interactive children still win their
/// own clicks), so nobody has to aim for the small checkbox.
fn explained_phase(
    ui: &mut egui::Ui,
    checked: &mut bool,
    title: &str,
    desc: &str,
    extra: impl FnOnce(&mut egui::Ui),
) {
    let frame = if *checked {
        theme::card_selected()
    } else {
        theme::card()
    };
    frame.show(ui, |ui| {
        ui.set_min_width(ui.available_width());
        ui.set_min_height(48.0);
        ui.horizontal_top(|ui| {
            ui.checkbox(checked, "");
            ui.vertical(|ui| {
                // Title and description are click targets too — but NOT the
                // whole card: a full-frame interact would steal clicks from
                // the collapsible list / radio buttons inside `extra`.
                // The checkbox and the card's raised surface show the state;
                // the title stays readable either way.
                let text = theme::label_strong(title);
                let title_resp = ui.add(egui::Label::new(text).wrap().sense(egui::Sense::click()));
                let desc_resp = ui.add(
                    egui::Label::new(
                        egui::RichText::new(desc)
                            .small()
                            .color(theme::subtle_text()),
                    )
                    .sense(egui::Sense::click()),
                );
                if title_resp.hovered() || desc_resp.hovered() {
                    ui.ctx().set_cursor_icon(egui::CursorIcon::PointingHand);
                }
                if title_resp.clicked() || desc_resp.clicked() {
                    *checked = !*checked;
                }
                extra(ui);
            });
        });
    });
}

/// How many columns an optimize-page checklist should use for the given
/// available width. Each item carries a full explanatory sentence (unlike
/// the short app names in the Install Apps grid), so this stays narrower --
/// capped at 2 -- rather than growing to 3-4 the way that grid does; a third
/// column would squeeze the "why" text into an uncomfortably narrow wrap.
fn option_grid_cols(available_w: f32) -> usize {
    if available_w >= 760.0 {
        2
    } else {
        1
    }
}

/// Column width for `option_grid_cols`, accounting for the grid's own
/// inter-column spacing.
fn option_grid_col_w(available_w: f32, cols: usize) -> f32 {
    ((available_w - 20.0 * (cols as f32 - 1.0)) / cols as f32).max(0.0)
}

/// One optimization row: the checkbox carries the title as its label (so
/// clicking the text toggles too), with the plain-language "why" underneath.
fn option_row(
    ui: &mut egui::Ui,
    checked: &mut bool,
    title: &str,
    why: &str,
    caution_badge: Option<&str>,
) {
    ui.horizontal(|ui| {
        ui.checkbox(checked, theme::label_strong(title));
        if let Some(badge) = caution_badge {
            ui.label(
                egui::RichText::new(badge)
                    .small()
                    .color(theme::warn_amber()),
            );
        }
    });
    ui.spacing_mut().item_spacing.y = 0.0;
    desc_pad().show(ui, |ui| {
        ui.add(
            egui::Label::new(egui::RichText::new(why).small().color(theme::subtle_text())).wrap(),
        );
    });
    ui.add_space(10.0);
}

/// Left padding that lines a description up under its checkbox label.
fn desc_pad() -> egui::Frame {
    egui::Frame::new().inner_margin(egui::Margin {
        left: 30,
        ..Default::default()
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn appearance_menu_opens_at_high_zoom_in_a_small_window() {
        for lang in [Lang::En, Lang::PtBr] {
            let ctx = egui::Context::default();
            theme::apply(&ctx);
            let mut app = DashboardApp::from_root(&ctx, None);
            app.lang = lang;
            app.startup_error = None;
            app.reboot = RebootFlags::default();
            let mut button_pos = None;
            let mut menu_visible = false;
            for pass in 0..6 {
                let mut input = egui::RawInput {
                    screen_rect: Some(egui::Rect::from_min_size(
                        egui::Pos2::ZERO,
                        egui::vec2(240.0, 180.0),
                    )),
                    ..Default::default()
                };
                if pass == 3 || pass == 4 {
                    let pos = button_pos.expect("Appearance menu button must be visible");
                    input.events = vec![
                        egui::Event::PointerMoved(pos),
                        egui::Event::PointerButton {
                            pos,
                            button: egui::PointerButton::Primary,
                            pressed: pass == 3,
                            modifiers: egui::Modifiers::NONE,
                        },
                    ];
                }
                let output = ctx.run(input, |ctx| app.draw(ctx));
                for clipped in output.shapes {
                    if let egui::epaint::Shape::Text(text) = clipped.shape {
                        if text.galley.text() == "\u{2699}" {
                            button_pos = Some(text.visual_bounding_rect().center());
                        }
                        if text.galley.text() == app.tr().language_label {
                            menu_visible = true;
                            assert!(text.visual_bounding_rect().right() <= 240.0);
                        }
                    }
                }
            }
            assert!(menu_visible, "Appearance menu did not open for {lang:?}");
        }
    }

    #[test]
    fn upkeep_release_messages_cover_new_current_local_and_error_states() {
        for lang in [Lang::En, Lang::PtBr] {
            for (relation, expected_en, expected_pt) in [
                (
                    std::cmp::Ordering::Greater,
                    "New version available",
                    "Nova versão disponível",
                ),
                (
                    std::cmp::Ordering::Equal,
                    "latest release",
                    "versão mais recente",
                ),
                (std::cmp::Ordering::Less, "newer than", "mais recente que"),
            ] {
                let ctx = egui::Context::default();
                theme::apply(&ctx);
                let mut app = DashboardApp::from_root(&ctx, None);
                app.lang = lang;
                app.upkeep_release = Some(Ok(Some(crate::self_update::ReleaseCheck {
                    version: "1.10.0".into(),
                    relation,
                    url: "https://github.com/joaovgaraujo/Upkeep/releases/tag/v1.10.0".into(),
                })));
                let output = ctx.run(egui::RawInput::default(), |ctx| {
                    egui::CentralPanel::default().show(ctx, |ui| app.draw_upkeep_release(ui, ctx));
                });
                let labels = output
                    .shapes
                    .iter()
                    .filter_map(|shape| match &shape.shape {
                        egui::epaint::Shape::Text(text) => Some(text.galley.text()),
                        _ => None,
                    })
                    .collect::<Vec<_>>()
                    .join(" ");
                assert!(
                    labels.contains(if lang == Lang::PtBr {
                        expected_pt
                    } else {
                        expected_en
                    }),
                    "{labels}"
                );
                assert!(!app.upkeep_check_loading);
                app.upkeep_release = Some(Err("HTTP 403".into()));
                let output = ctx.run(egui::RawInput::default(), |ctx| {
                    egui::CentralPanel::default().show(ctx, |ui| app.draw_upkeep_release(ui, ctx));
                });
                assert!(output.shapes.iter().any(|shape| matches!(&shape.shape,
                    egui::epaint::Shape::Text(text) if text.galley.text().contains(if lang == Lang::PtBr { "Não foi possível" } else { "Could not check" }))));
            }
        }
    }

    #[test]
    fn layouts_fit_small_windows_high_zoom_and_both_languages() {
        // Render the real pages without a native window, engine or filesystem writes.
        // Width/height are usable pixels divided by display DPI and UI zoom.
        for lang in [Lang::En, Lang::PtBr] {
            for (width, height, scale) in [
                (480.0, 360.0, 2.0),
                (820.0, 560.0, 1.5),
                (1366.0, 768.0, 1.25),
                (1920.0, 1080.0, 2.0),
                (3840.0, 2160.0, 1.5),
            ] {
                for page in [
                    Page::Update,
                    Page::Install,
                    Page::NewPc,
                    Page::Optimize,
                    Page::Tools,
                    Page::System,
                    Page::Advanced,
                ] {
                    let ctx = egui::Context::default();
                    theme::apply(&ctx);
                    let mut app = DashboardApp::from_root(&ctx, None);
                    app.lang = lang;
                    app.page = page;
                    app.startup_error = None;
                    app.reboot = RebootFlags::default();
                    app.tasks_fetched = true;
                    app.services_fetched = true;
                    app.autostart_fetched = true;
                    if std::env::var_os("UPKEEP_LAYOUT_RELEASE").is_some() {
                        app.upkeep_release = Some(Ok(Some(crate::self_update::ReleaseCheck {
                            version: "1.10.0".into(),
                            relation: std::cmp::Ordering::Greater,
                            url: "https://github.com/joaovgaraujo/Upkeep/releases/tag/v1.10.0"
                                .into(),
                        })));
                    }
                    if page == Page::Update && std::env::var_os("UPKEEP_LAYOUT_INITIAL").is_none() {
                        app.updates_checked = true;
                        app.update_items = (0..18)
                            .map(|index| crate::updates::UpdateItem {
                                id: format!("Example.Application{index}"),
                                name: format!(
                                    "Application {} — Development tools and utilities",
                                    index + 1
                                ),
                                current: "1.137.0".into(),
                                available: "1.138.0".into(),
                                selected: true,
                            })
                            .collect();
                    }
                    let repo = Path::new(env!("CARGO_MANIFEST_DIR")).parent().unwrap();
                    if page == Page::Update && std::env::var_os("UPKEEP_LAYOUT_PAGE_ONLY").is_none()
                    {
                        app.update_plan = Some(crate::updates::UpdatePlan {
                            items: app.update_items.clone(),
                            windows: true,
                            store: true,
                            steam: true,
                            other_apps: true,
                            // A lagging WinGet install with a switch to npm chosen,
                            // so the AI CLI section is laid out too.
                            ai_cli: vec![crate::updates::AiCliTool {
                                key: "claude-code".into(),
                                name: "Claude Code".into(),
                                winget_id: "Anthropic.ClaudeCode".into(),
                                installs: vec![crate::updates::AiCliInstall {
                                    method: "winget".into(),
                                    version: "2.1.302".into(),
                                }],
                                latest: [
                                    ("npm", "2.1.317"),
                                    ("native", "2.1.317"),
                                    ("winget", "2.1.302"),
                                ]
                                .into_iter()
                                .map(|(m, v)| (m.to_string(), v.to_string()))
                                .collect(),
                                targets: vec!["npm".into(), "native".into(), "winget".into()],
                                preferred: "npm".into(),
                            }],
                            skills: vec![
                                crate::updates::AgentSkill {
                                    name: "setup-matt-pocock-skills".into(),
                                    source: "GitHub mattpocock/skills".into(),
                                    keep: false,
                                },
                                crate::updates::AgentSkill {
                                    name: "rossmann-voice".into(),
                                    source:
                                        "git.example.org/joaovguedes/claude-skills/rossmann-voice"
                                            .into(),
                                    keep: true,
                                },
                            ],
                            ..Default::default()
                        });
                    }
                    app.bundle_apps = load_bundle(repo, None).unwrap();
                    app.presets = discover_presets(&repo.join("presets"));
                    let mut texture_updates = Vec::new();
                    let snapshot_dir = std::env::var_os("UPKEEP_LAYOUT_SNAPSHOTS");
                    let snapshot = snapshot_dir.is_some()
                        && (width == 820.0 || width == 1920.0)
                        && matches!(page, Page::Update | Page::Install | Page::Optimize);
                    for pass in 0..36 {
                        let input = egui::RawInput {
                            screen_rect: Some(egui::Rect::from_min_size(
                                egui::Pos2::ZERO,
                                egui::vec2(width / scale, height / scale),
                            )),
                            events: if pass >= 33 {
                                vec![
                                    egui::Event::PointerMoved(egui::pos2(
                                        100.0,
                                        height / scale - 50.0,
                                    )),
                                    egui::Event::MouseWheel {
                                        unit: egui::MouseWheelUnit::Point,
                                        delta: egui::vec2(0.0, -500.0),
                                        modifiers: egui::Modifiers::NONE,
                                    },
                                ]
                            } else {
                                Vec::new()
                            },
                            ..Default::default()
                        };
                        let output = ctx.run(input, |ctx| app.draw(ctx));
                        if snapshot {
                            for (_, delta) in &output.textures_delta.set {
                                let egui::ImageData::Color(image) = &delta.image;
                                texture_updates.push(serde_json::json!({"pos": delta.pos, "size": image.size,
                                    "pixels": image.pixels.iter().map(|c| c.to_array()).collect::<Vec<_>>() }));
                            }
                            if pass == 32 {
                                let meshes: Vec<_> = ctx.tessellate(output.shapes.clone(), output.pixels_per_point)
                                    .into_iter().filter_map(|p| match p.primitive {
                                        egui::epaint::Primitive::Mesh(m) => Some(serde_json::json!({
                                            "clip": [p.clip_rect.min.x, p.clip_rect.min.y, p.clip_rect.max.x, p.clip_rect.max.y],
                                            "vertices": m.vertices.iter().map(|v| (v.pos.x, v.pos.y, v.uv.x, v.uv.y, v.color.to_array())).collect::<Vec<_>>(),
                                            "indices": m.indices
                                        })), _ => None
                                    }).collect();
                                let dir = PathBuf::from(snapshot_dir.as_ref().unwrap());
                                std::fs::create_dir_all(&dir).unwrap();
                                std::fs::write(dir.join(format!("{lang:?}-{page:?}-{width}.json")), serde_json::to_vec(&serde_json::json!({
                                    "width": width, "height": height, "scale": scale, "textures": texture_updates, "meshes": meshes
                                })).unwrap()).unwrap();
                            }
                        }

                        // Data pages intentionally scroll horizontally. Other pages
                        // must wrap their text, rather than silently clipping it.
                        if !matches!(page, Page::System | Page::Advanced) {
                            for clipped in &output.shapes {
                                if let egui::epaint::Shape::Text(text) = &clipped.shape {
                                    let bounds = text.visual_bounding_rect();
                                    if bounds.intersects(clipped.clip_rect) {
                                        assert!(bounds.right() <= clipped.clip_rect.right() + 2.0,
                                            "{lang:?} {page:?} {width}x{height}/{scale}: text clipped: {:?}, bounds={bounds:?}, clip={:?}", text.galley.text(), clipped.clip_rect);
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    #[test]
    fn full_update_is_selected_by_default() {
        let ctx = egui::Context::default();
        let app = DashboardApp::from_root(&ctx, None);
        assert!(app.cat_store && app.cat_apps && app.cat_steam);
        // The portable build never asks for administrator rights.
        assert_eq!(app.cat_windows_update, !crate::USER_MODE);
        assert_eq!(app.cat_feature_update, feature_update_offered());
        assert!(app.run_other_apps);
        assert!(!app.is_running);
    }

    #[test]
    fn confirmation_shows_multiple_apps_and_keeps_actions_visible() {
        for lang in [Lang::En, Lang::PtBr] {
            for size in [egui::vec2(960.0, 540.0), egui::vec2(546.0, 373.0)] {
                let ctx = egui::Context::default();
                theme::apply(&ctx);
                let mut app = DashboardApp::from_root(&ctx, None);
                app.lang = lang;
                app.update_plan = Some(crate::updates::UpdatePlan {
                    items: (0..20)
                        .map(|i| crate::updates::UpdateItem {
                            id: format!("Example.App{i}"),
                            name: format!("Application {i}"),
                            current: "1.0".into(),
                            available: "2.0".into(),
                            selected: true,
                        })
                        .collect(),
                    windows: true,
                    store: true,
                    steam: true,
                    other_apps: true,
                    ..Default::default()
                });
                for pass in 0..8 {
                    let output = ctx.run(
                        egui::RawInput {
                            screen_rect: Some(egui::Rect::from_min_size(egui::Pos2::ZERO, size)),
                            ..Default::default()
                        },
                        |ctx| app.draw_update_confirmation(ctx),
                    );
                    if pass == 7 {
                        let visible: Vec<_> = output
                            .shapes
                            .iter()
                            .filter_map(|shape| {
                                if let egui::epaint::Shape::Text(text) = &shape.shape {
                                    let bounds = text.visual_bounding_rect();
                                    if shape.clip_rect.contains_rect(bounds) {
                                        return Some((text.galley.text(), bounds));
                                    }
                                }
                                None
                            })
                            .collect();
                        assert!(
                            visible
                                .iter()
                                .filter(|(text, _)| text.starts_with("Application "))
                                .count()
                                >= 2,
                            "At least two complete app rows must be visible at {size:?}"
                        );
                        let label = if lang == Lang::PtBr {
                            "Confirmar e atualizar"
                        } else {
                            "Confirm and update"
                        };
                        let (_, bounds) = visible
                            .iter()
                            .find(|(text, _)| *text == label)
                            .expect("Confirm must be visible");
                        assert!(bounds.bottom() <= size.y, "Actions must remain on screen");
                    }
                }
            }
        }
    }

    #[test]
    fn cancelling_update_confirmation_never_starts_a_run() {
        let ctx = egui::Context::default();
        let mut app = DashboardApp::from_root(&ctx, None);
        app.lang = Lang::En;
        app.update_plan = Some(crate::updates::UpdatePlan {
            store: true,
            ..Default::default()
        });
        let mut cancel_position = None;
        for pass in 0..5 {
            let mut input = egui::RawInput {
                screen_rect: Some(egui::Rect::from_min_size(
                    egui::Pos2::ZERO,
                    egui::vec2(800.0, 700.0),
                )),
                ..Default::default()
            };
            if pass >= 3 {
                let pos = cancel_position.expect("Cancel must be visible");
                input.events = vec![
                    egui::Event::PointerMoved(pos),
                    egui::Event::PointerButton {
                        pos,
                        button: egui::PointerButton::Primary,
                        pressed: pass == 3,
                        modifiers: egui::Modifiers::NONE,
                    },
                ];
            }
            let output = ctx.run(input, |ctx| app.draw_update_confirmation(ctx));
            for clipped in output.shapes {
                if let egui::epaint::Shape::Text(text) = clipped.shape {
                    if text.galley.text() == "Back" {
                        cancel_position = Some(text.visual_bounding_rect().center());
                    }
                }
            }
            assert!(!app.is_running);
            assert!(app.selected_update_ids.is_none());
        }
        assert!(app.update_plan.is_none());
    }
}

#[cfg(test)]
mod summary_value_tests {
    use super::*;

    #[test]
    fn a_step_that_had_nothing_to_do_is_not_an_error() {
        for v in [
            "ok - restart to finish",
            "checked",
            "not installed",
            "skipped - topgrade unavailable, see [warn] above",
            "n/a",
        ] {
            assert!(summary_value_is_benign(v), "{v}");
        }
        assert!(!summary_value_is_benign("error - see log, exit 1"));
        assert!(!summary_value_is_benign("error"));
    }
}
