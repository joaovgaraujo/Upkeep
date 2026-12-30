# Upkeep

**English** | [Português (BR)](README.pt-BR.md)

Update everything on a Windows PC from one window, and set up a new one from
scratch.

Upkeep is a Rust/egui dashboard wrapping a batch engine that drives
[topgrade](https://github.com/topgrade-rs/topgrade), winget, Chocolatey,
Windows Update, the Microsoft Store, Steam and JDownloader. It also ships a
new-PC path: restore point, tweaks, drivers, and an app catalog with presets.

## Read this before running it

**Upkeep runs elevated.** The GUI carries a `requireAdministrator` manifest and
the engine inherits that elevation, because installing updates system-wide
needs it. That has consequences worth understanding:

- **It runs third-party scripts as administrator.** The new-PC and Optimize
  tweaks run [winutil](https://github.com/ChrisTitusTech/winutil), pinned to
  the release in `vendor/winutil` and checked against the SHA-256 in
  `pin.json` before each run, so a new winutil release cannot change what a
  tweak does until the pin is moved with `vendor/winutil/Update-Winutil.ps1`
  (which also runs `tests/Winutil.Tests.ps1`). The "Open winutil" tool still
  opens the
  live `irm https://christitus.com/win | iex`. Chocolatey is bootstrapped from
  `community.chocolatey.org/install.ps1`. These are remote code run as admin,
  triggered by you, and you should be comfortable with that before using
  those features.
- **It auto-installs tooling** it depends on: Chocolatey, topgrade, and the
  `PSWindowsUpdate` PowerShell module.
- **Game launchers are started without administrator rights**, through a
  scheduled task. If Windows refuses that task, they start as administrator
  for the session, and so do games launched from them; the log says so.

## Update monitor (1.10.0)

Turn on **Tell me when there are updates** on the Update page or in the gear
menu. A small program, `UpkeepMonitor.exe`, then starts when you sign in and
shows an icon next to the clock. Every 6 hours it looks for:

- app updates in winget, leaving out pinned and ignored apps;
- Windows updates found by Windows' own last scan;
- a new Upkeep release on GitHub.

It shows one notification for each new version, and the icon has an orange dot
while updates are pending. It runs without administrator rights and never
installs anything; clicking the notification opens Upkeep. It does not check
while an update is running or while battery saver is on.

It is off by default. To turn it off again, use the same switch or right-click
the icon. To check more or less often, change `Hours` in
`%LOCALAPPDATA%\Upkeep\monitor.json`.

## Defaults you may want to change

- **Updates blocked by an open program finish at the next start (1.10.0).**
  Upkeep saves the installer in `Program Files\Upkeep\Pending`, checks it
  against winget's SHA-256, and the scheduled task `Upkeep Pending Installs`
  runs it as SYSTEM when Windows starts. The task removes itself when done.
  Delete it in Task Scheduler to cancel. Only apps installed for all users.
- **Full updates are the default (1.7.0).** Windows Update, Microsoft Store,
  Steam, developer tools and other supported updaters start selected alongside
  WinGet apps. Check available apps, then **Review and update**. Services detect
  their own pending items during execution; the preview lists WinGet packages.
  You can deselect categories. Existing pins, ignored WinGet apps and EA guards
  still apply. Other package managers may update an app unchecked in WinGet.
  The confirmation has one scrollable list and always-visible actions.

- **Interface defaults follow Windows.** A new settings file uses the Windows
  display language (English or Portuguese, with English fallback) and the
  Windows accessibility text size. Use **Appearance & language** to change
  these; **Follow Windows** restores automatic language selection. Existing
  saved language choices are preserved. Navigation and cards adapt to window
  size and zoom; wide data tables can scroll horizontally.

- **EA updates are manual.** An EA installer initiated an unwanted Windows
  restart during a winget upgrade. Upkeep now enforces an EA blocking pin in
  winget and an `ea-app` pin in Chocolatey before updating applications. It
  also stops automatically launching or reinstalling EA. If either guard
  fails, the run stops. Update EA manually when you can tolerate a restart.
- **The 26H2 upgrade is part of a full run (1.8.0).** Windows 11 26H2 ships as
  an enablement package, so the step clears any feature-update deferral (the
  one WinUtil's "security updates only" tweak leaves behind, saved so it can be
  restored), installs the prerequisite cumulative update, then applies
  KB5121794 - taking it from Windows Update when the rollout has reached the
  machine, and from Microsoft's delivery CDN when it has not. Only packages
  validly signed by Microsoft are installed. It needs a restart to finish and
  never performs one itself; the summary says `ok - restart required`. Machines
  already on 26H2, or on a build the enablement package does not apply to,
  report `skipped`. Untick **Windows version upgrade (26H2)** to leave the
  Windows version alone.
- **Windows Update has one owner.** Topgrade's `system` step is disabled;
  the explicit Windows Update step uses `-IgnoreReboot`, and Topgrade's
  `updates_auto_reboot` is explicitly `"no"`. These controls do not override
  independent Windows restart schedules or every third-party installer.
- **Independent clients run alongside everything else (1.8.0).** Store,
  JDownloader and Steam run in up to three hidden workers, started *before*
  the package managers instead of after them, and joined before the summary is
  printed. None of them calls winget, choco or msiexec, so there is no
  installer contention, and Steam's game downloads stop adding their time to
  the total. Each worker has a timeout; results and output are retained in the
  run log. Package managers stay sequential among themselves, and Windows
  servicing still runs on its own.
- **Failed steps now report failure.** Topgrade errors and unresolved winget
  upgrades appear as errors in the summary and produce a nonzero engine exit.
- **Apps winget cannot update here are listed, not failed (1.8.2).** A
  per-user install whose manifest is machine-only, an installer that changed
  type (Sunshine, NSIS to WiX), or an app that updates itself is listed before
  the summary under "Needs a manual update", with the reason and the command
  to fix it. The winget row then reads `ok - some apps need a manual update`.
  Upkeep also fixes the common cases itself: it closes Epic before its MSI
  runs, updates per-user Inno installs such as Zed with their own installer,
  leaves Edge to EdgeUpdate, and holds back Git for Windows for the run while
  Git Bash or anything else from its folder is running.
- **Claude Code and Codex CLI (1.8.2).** Updated through whichever channel
  installed them: npm globals with `npm install -g`, Claude Code's native
  installer and the Codex standalone installer with their own `update`
  command. winget, Chocolatey, Scoop and Store installs are covered by those
  steps. topgrade's own Claude Code step is turned off so it is not updated
  twice (1.8.3).
- **Fewer false errors (1.8.3).** A Windows Update pass that fails is
  retried once, and the row only reads `error` if the retry fails too. When
  Windows Update does not offer the cumulative update 26H2 needs first, the
  26H2 step lists it under "Needs a manual update" instead of asking for a
  restart that would not help. An App Installer upgrade that reports success
  is not installed a second time.
- **Programs in use no longer fail the run (1.8.4).** While `uv run` or
  `uvx` processes are running, topgrade's uv step is skipped for that run and
  `uv tool upgrade --all` runs directly; only uv's cache cleanup waits for
  another run. Git for Windows is held back in winget as well as Chocolatey
  while Git Bash or anything else from its folder is running. Apps whose
  installer reports success while Windows keeps listing the old version, and
  Store apps that are open (`0x80073D02`), go under "Needs a manual update"
  instead of turning their row red.
- **Store updates are checked against the installed version (1.8.5).** The
  Store step waits for all queued apps together, for up to 10 minutes, and
  stops early once nothing has moved for 3 minutes. An app counts as updated
  only if its installed version changed; the others are listed as open,
  cancelled by the Store, or still queued. A winget installer that reported
  success without changing the version (Logitech G HUB) is not run again
  until winget offers a newer version.
- **Choose how Claude Code and the Codex CLI are installed (1.8.6).** The
  update check finds each install (npm, the tool's own installer, WinGet)
  and the version every method offers; WinGet's Claude Code can lag npm by
  several releases. Confirm updates has an "Update with" choice per tool,
  saved in `settings.json` under `AiCliChannels`. A switch installs through
  the new method, checks it, and only then removes the old install.
  (1.8.6 shipped with this step failing on every run; fixed in 1.8.7.)
- **Battle.net is left to its own updater (1.8.7).** winget cannot upgrade
  it without an install location, so the winget step skips it; Battle.net
  updates itself when Upkeep starts it after the updates.
- **Claude Code skills, G HUB and the NVIDIA driver (1.8.8).** Skills in
  `~\.claude\skills` are updated from their source: GitHub through
  `gh skill`, any git repo (list your own under `AgentSkillRepos`, private
  Gitea repos use `GITEA_TOKEN`), or graphify's installer. Edited skills are
  left alone, and each replaced copy is backed up first. Confirm updates
  lets you keep any skill as it is. G HUB's own updater runs even when its
  service is disabled, and the service is put back afterwards. A newer
  NVIDIA driver is listed at the end of the run with an "Open NVCleanstall"
  button. (1.8.8 was not published; these ship in 1.8.9.)
- **Faster runs, and runs over SSH (1.8.9).** winget installs packages whose
  installer doesn't use Windows Installer in a second lane, alongside the
  rest, and topgrade's language and tool updaters run during winget. Started
  over SSH, the engine runs itself in the signed-in desktop session (winget
  doesn't start in an SSH session) and streams the output back.
- **Downloads ahead (1.9.0).** Every pending winget package downloads at once,
  four at a time, into winget's own cache, and each installs as its download
  finishes. If Windows PowerShell can't start for your normal user (a dead
  network drive does this), normal-user updates are skipped after a
  20-second check instead of stalling the run.
- **Dead network drives don't hold up a run (1.9.2).** When Windows PowerShell
  can't start for your normal user, the Claude Code skills and the AI CLIs
  update from the engine's own process instead, as the same account. Over SSH,
  the hand-off to the desktop session no longer starts Windows PowerShell in
  the SSH session, so it starts in a second instead of waiting on the drives.
- **No more waiting on a stuck download; RustDesk updates (1.9.3).** A
  download that winget starts ahead of time and that never finishes is stopped
  after 5 minutes, and winget downloads that package during the install. The
  end of the winget step no longer waits on it. RustDesk, which winget has no
  package for, updates from its signed GitHub release. The progress bar follows
  how long your earlier runs took and shows the time left.
- **winget's list is read right; skills have one owner (1.9.4).** A table
  where two column labels sit one space apart no longer reads as nothing
  pending. Skills the `skills` CLI tracks are left to topgrade's Skills step,
  and files in the skills folder your account can't open get their access back.
- **Startup items stay the way you set them (1.9.5).** The Scheduled tasks tab
  lists every app's task with when it runs. Startup and Scheduled tasks each
  have a button that turns off everything marked safe to turn off. What you
  turn off there is turned off again after app updates that re-enable it.
- **G HUB's updater stays on Manual (1.9.6).** Startup & Services no longer
  lists Logitech G HUB's updater service as safe to turn off. G HUB starts it
  when it opens and fails when it's disabled.
- **PowerShell 7.7 installs by itself (1.9.7).** winget ships 7.7 only as an
  MSIX package, which it can't upgrade a 7.6 MSI install into. Upkeep installs
  the MSIX, then removes the MSI. A download the publisher's server refuses
  (403 or 404) is listed for a manual update instead of failing winget.
- **Shorter runs, and a version without administrator rights (1.9.8).**
  Chocolatey no longer reinstalls an app winget has just updated, and the quick
  topgrade steps now run alongside winget when started from the dashboard.
  `Upkeep-NoAdmin.zip` never shows a UAC prompt. It updates apps installed for
  your account, the Store, Steam and your developer tools, and skips Windows
  Update, Chocolatey and apps installed for all users.
- **A calmer dashboard, 262 apps (1.9.9).** One header bar, green only for the
  main button, a search box on Install apps, switches on Startup & Services,
  and the System theme follows Windows' dark setting. The 26H2 option is hidden
  on a PC that already has it. Chocolatey and topgrade leave alone every app
  winget tracks, and winget is found even when its folder is missing from PATH.
- **Shorter runs (1.9.14).** Updates that don't affect each other now run at the
  same time. A run with nothing to install took 1 min 31 s on a Windows 11 PC. A
  skill blocked by its security audit no longer stops the others from updating,
  and a Store app held by its own background service can update.
- **Fewer false errors (1.9.13).** Works with topgrade 18. RustDesk updates again after its new
  certificate, a GitHub lookup that never answers no longer holds up the run,
  and an update blocked by the publisher or by a program in use is listed for a
  manual update with the reason instead of failing winget.
- **One-click Upkeep updates, NVIDIA driver (1.9.12).** "Update now" downloads
  the new Upkeep, checks its SHA-256, installs it and opens it again. New PC
  setup installs the newest NVIDIA driver without the NVIDIA App (can be
  unticked), and the Update page offers it. Optimize no longer runs an update.
- **New PC setup fixes (1.9.11).** Turning off Smart App Control no longer
  stops setup, and an app that fails because a restart is pending is
  installed after the restart.
- **New PC setup updates everything (1.9.10).** It ends with a full update and
  turns more on by default, such as dark mode, less telemetry and fewer
  preinstalled apps. Each one can be unticked. The version without
  administrator rights now works on a fresh PC, and an update run that stops
  early no longer reports success.

- **Pins: read this one.** A pinned package stops receiving updates,
  *including security updates*. Four packages ship pinned, for two different
  reasons:
  - **Adobe Acrobat Reader** (`.64-bit`, `.32-bit`, `Acrobat.Pro`, and the
    Chocolatey equivalents) is pinned **by the author's preference**, not for
    any technical reason. Acrobat is a frequent target for exploited
    vulnerabilities, so leaving this in place means running a knowingly
    outdated PDF reader. **If you are not the author, you probably want to
    remove it**, either from the Pins tab or with:
    ```
    winget pin remove --id Adobe.Acrobat.Reader.64-bit
    choco  pin remove -n=adobereader
    ```
  - **MiKTeX** and **Heroic** are pinned because their own updaters are
    broken; pinning removes a guaranteed per-run failure and costs nothing.
- `apps.json` and `presets/` are a curated catalog, not a recommendation.
  Read them before running the new-PC path.

## On a freshly installed PC

The new-PC path is built to keep going when a fresh Windows install is only
half ready, instead of hanging on the first thing that is missing:

- **No Visual C++ Redistributable needed.** The C runtime is linked into
  `Upkeep.exe`.
- **No GPU driver needed.** Without OpenGL 2.0 (e.g. still on "Microsoft Basic
  Display Adapter") the GUI falls back from OpenGL to DirectX 12, which also
  runs on Windows' software renderer. Any other startup failure shows an error
  box instead of the window silently never appearing.
- **Smart App Control.** On a clean Windows 11 install it starts in
  evaluation mode and can switch itself on, after which it blocks unsigned or
  new installers, drivers and DLLs. Git, for example, can fail with **Bad
  Image** for `zlib1.dll` and status `0xc0e90002`. Setup reports the state on
  every run, and lists the files Smart App Control blocked during the run
  (CodeIntegrity event 3077, policy `VerifiedAndReputableDesktop`). Tick
  **Turn off Smart App Control** on the New PC page (or pass
  `-DisableSmartAppControl`) to turn it off before drivers and apps are
  installed; the previous state is saved in the report. If Windows keeps
  enforcing it until a restart, setup says so and offers the restart. This
  lowers protection for the whole PC: recent Windows 11 builds can turn it
  back on in **Windows Security > App & browser control**, older ones only
  after a reset. On a managed PC, ask your administrator instead.
- **Windows blocks the installer.** With Smart App Control on,
  `Upkeep-Setup.exe` can fail with "An Application Control policy has blocked
  this file", because Upkeep is not signed. Download `Upkeep-Portable.zip`
  instead, extract it and run `Upkeep.exe`. In a test on Windows 11 build
  26300 the installer was blocked and the portable version started. Windows
  decides by each file's reputation, so it can block the portable version
  too. In that case, Smart App Control has to be turned off in
  **Windows Security > App & browser control** before Upkeep can run.
- **Restart pending (Windows Update).** The few winutil tweaks that go
  through Windows servicing (Recall removal, component cleanup, reserved
  storage, optional features) are deferred. A prompt offers restart now,
  continuation after a later manual restart, or cancellation. Only approved
  continuation runs after the next restart and sign-in. Installers that enable Windows
  features (Docker Desktop, WSL and WSL distros) are skipped with a message
  until you restart.
- **Nothing waits forever.** winutil (`WinutilTimeoutMin`, default 20), each
  app install (`AppInstallTimeoutMin`, 30) and SDIO (`SDIOTimeoutMin`, 45) run
  under a time limit; a stuck process tree is stopped and the run continues.
- **SDIO download server unreachable** (happens from some Brazilian networks):
  SDIO is skipped when it would have to download and its server does not
  answer; Windows Update and the PC maker's updater still provide drivers.
- **Intel Thunderbolt driver on USB4 controllers.** SDIO installs Intel's
  standalone Thunderbolt driver on controllers meant for the Windows inbox
  USB4 driver, which disables the port. Setup now leaves driver replacement
  off by default and does not automatically apply the machine-specific
  `Repair-Usb4Driver.ps1`; that tool remains available separately.
- **winget missing** on a new install: App Installer is registered first, then
  Microsoft's WinGet repair module is tried. Chocolatey is prepared independently
  and used as a catalog-based fallback. Failures are recorded per app.
- **Preview, retry and recovery:** see [1.5.0 release notes](docs/RELEASE-1.5.0.md)
  for conservative defaults, failed-only retries, reports and registry rollback.
  [1.5.1 adds opt-in restart continuation](docs/RELEASE-1.5.1.md), including
  WSL feature preparation before Docker installation. Reports, including the
  list of apps that need a manual update, are written to
  `%LOCALAPPDATA%\Upkeep\Reports`.

## Optional: startup timings

The Startup page can show how long each startup item takes. That data is not
shipped: it would be one machine's numbers presented as if they were yours,
so the Time column stays blank until you supply `boot-times.json` next to the
executable:

```json
{
  "_comment": "seconds per startup item; matched case-insensitively by name",
  "some background service": 4.7,
  "another autostart app": 1.1
}
```

Keys are lowercased item or display names; per-user suffixes like `_223a20`
are stripped before lookup. A missing or malformed file is ignored.

## Building

Requires a Rust toolchain (MSVC) and, for the installer, Inno Setup 6.

```powershell
cd gui
cargo build --release          # produces gui\target\release\Upkeep.exe
cargo test --release           # GUI and engine tests
cd ..
Invoke-Pester -Path .\tests    # PowerShell step tests (Pester 5.7.1, Windows PowerShell 5.1)

.\Build-Portable.ps1           # dist\Upkeep-Portable.zip + dist\Upkeep\
.\Build-Portable.ps1 -NoAdmin  # dist\Upkeep-NoAdmin.zip, never asks for admin
.\Build-Installer.ps1          # dist\Upkeep-Setup.exe
```

The exe finds its resources by walking up from its own directory looking for
`SystemUpdate_Topgrade.bat`, so the portable folder works from anywhere.

## Layout

| Path | What it is |
| --- | --- |
| `gui/` | Rust/egui dashboard (`dashboard_core` lib + `Upkeep` bin) |
| `SystemUpdate_Topgrade.bat` | the update engine; runnable standalone |
| `steps/` | the engine's steps: winget, topgrade, Windows Update and the 26H2 upgrade, Store, Steam, JDownloader, AI CLIs, launchers, the manual-update list |
| `tests/` | Pester tests for the steps and the new-PC path |
| `Setup-NewPC.ps1` | one-shot new-PC setup |
| `Repair-Usb4Driver.ps1` | removes a wrong Intel Thunderbolt driver from USB4 controllers |
| `Install-Apps.ps1`, `apps.json`, `presets/` | app catalog and installer |
| `installer/` | Inno Setup script |
| `UpdateDashboard.ps1`, `Functions.ps1` | legacy WPF dashboard, superseded |

## Status

Personal project, shared in case it is useful. It is developed against one
Windows 11 machine, so paths and assumptions elsewhere may need adjusting.
No warranty. See [LICENSE](LICENSE).
