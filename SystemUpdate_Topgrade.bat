@echo off
setlocal EnableDelayedExpansion
chcp 65001 >nul
rem ============================================================
rem  SystemUpdate_Topgrade.bat
rem  Self-elevating launcher that runs topgrade with config at
rem  %APPDATA%\topgrade.toml. Installs topgrade if missing.
rem  Pins live in the [pins] section and are managed from the GUI's Pins tab.
rem ============================================================

rem -- Interactive vs dashboard mode ----------------------------------------
rem    The GUI spawns us with stdin redirected to NUL. Both `pause` and
rem    `timeout` refuse to run without a console input handle and abort with
rem    "ERROR: Input redirection is not supported, exiting the process
rem    immediately." on STDERR -- which the dashboard pipes straight into its
rem    log, where it reads as a failure even though nothing went wrong.
rem    DASHBOARD_RUN=1 (set by the GUI) means "nobody is watching this
rem    window": skip every prompt and the closing countdown.
set "INTERACTIVE=1"
if "%DASHBOARD_RUN%"=="1" set "INTERACTIVE=0"

rem -- Portable user mode: never ask for administrator rights ----------------
rem    UPKEEP_USER_MODE=1 is set by Upkeep-NoAdmin.exe (built with the
rem    "portable" feature, asInvoker manifest). The run stays unelevated and
rem    only updates what this Windows account can update by itself:
rem    per-user winget apps, the Store, language tools, extensions, skills,
rem    Steam and JDownloader. Windows Update, the 26H2 step, Chocolatey,
rem    machine-wide apps, G HUB, RustDesk and the startup restores need
rem    administrator rights and are skipped. RunAsInvoker makes an installer
rem    that asks for elevation fail instead of showing a UAC prompt.
set "USER_MODE=0"
if "%UPKEEP_USER_MODE%"=="1" set "USER_MODE=1"
if "%USER_MODE%"=="0" goto :elevate
set "DASHBOARD_SKIP_WINUPDATE=1"
set "DASHBOARD_SKIP_FEATUREUPDATE=1"
set "__COMPAT_LAYER=RunAsInvoker"
echo [portable] Running without administrator rights: Windows Update, Chocolatey, machine-wide apps and services are skipped.
goto :after_elevate

rem -- Self-elevate to administrator (UAC prompt) ---------------------------
:elevate
net session >nul 2>&1
if %errorLevel% neq 0 (
    echo Requesting administrator elevation...
    powershell -NoProfile -Command "$p = Start-Process -FilePath '%~f0' -Verb RunAs -PassThru -ErrorAction Stop" 2>nul
    if errorlevel 1 (
        echo.
        echo Elevation was declined or failed. This script requires administrator
        echo rights to update system packages. Nothing was changed.
        if "%INTERACTIVE%"=="1" pause
        (set "ABORT_RC=1" & goto :abort_exit)
    )
    exit /b
)
:after_elevate

rem -- Shorten PATH: drop duplicate and missing folders ----------------------
rem    npx puts its own folders in front of PATH and runs the package through
rem    cmd.exe. With an 8,056-character PATH that went past cmd's 8,191 limit
rem    and topgrade's Skills step failed with "'skills' is not recognized"
rem    (2026-11-23). Removing duplicates and folders that no longer exist took
rem    it to 5,431 here. Order is kept; the first copy of each folder wins.
for /f "delims=" %%P in ('powershell -NoProfile -Command "$seen=@{}; @($env:Path -split ';' | Where-Object { $_ -and -not $seen.ContainsKey($_.TrimEnd('\').ToLower()) -and (Test-Path -LiteralPath $_) } | ForEach-Object { $seen[$_.TrimEnd('\').ToLower()]=1; $_ }) -join ';'"') do set "PATH=%%P"

rem -- Started over SSH: run in the desktop session instead -------------------
rem    winget (a packaged app) does not start in an SSH session ("Access is
rem    denied"), and normal-user updates need the user's desktop. The engine
rem    runs again there (:relay at the end of this file), its output printed
rem    here and its exit code returned.
if defined SSH_CONNECTION if not "%UPKEEP_IN_DESKTOP%"=="1" (
    call :relay
    (set "ABORT_RC=!RELAY_RC!" & goto :abort_exit)
)

rem -- Single-instance guard: recover dead owners immediately ----------------
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0steps\Manage-EngineLock.ps1" -Action Acquire
if errorlevel 1 (
    if "%INTERACTIVE%"=="1" pause
    (set "ABORT_RC=1" & goto :abort_exit)
)

rem Selected app runs deliberately bypass other update providers.
if "%UPKEEP_SELECTED_ONLY%"=="1" (
    powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0steps\Update-SelectedApps.ps1"
    set "SELECTED_RC=!errorLevel!"
    powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0steps\Manage-EngineLock.ps1" -Action Release
    (set "ABORT_RC=!SELECTED_RC!" & goto :abort_exit)
)

echo.
echo ========================================
echo   System Update via Topgrade
echo ========================================
echo.
for /f "delims=" %%I in ('powershell -NoProfile -Command "Get-Date -Format o"') do set "RUN_START=%%I"

rem -- Pre-flight: ensure winget is available -------------------------------
if "%DASHBOARD_SKIP_APPS%"=="1" goto :after_winget_preflight
rem    winget lives in the per-user WindowsApps folder. When that folder has
rem    dropped out of the saved user PATH (seen 2026-11-28, cause unknown), an
rem    elevated run builds its PATH from the registry without it and every
rem    winget step was skipped, though winget was installed and working.
where winget >nul 2>&1
if %errorLevel% neq 0 if exist "%LOCALAPPDATA%\Microsoft\WindowsApps\winget.exe" (
    set "PATH=%LOCALAPPDATA%\Microsoft\WindowsApps;%PATH%"
    echo [setup] winget's folder is missing from your user PATH; added it for this run. Windows normally lists %%LOCALAPPDATA%%\Microsoft\WindowsApps there.
)
where winget >nul 2>&1
if %errorLevel% neq 0 (
    echo [setup] winget not found. Trying to register App Installer...
    powershell -NoProfile -ExecutionPolicy Bypass -Command ^
      "Get-AppxPackage Microsoft.DesktopAppInstaller | ForEach-Object { Add-AppxPackage -DisableDevelopmentMode -Register (Join-Path $_.InstallLocation 'AppXManifest.xml') -ErrorAction SilentlyContinue }"
    where winget >nul 2>&1
    if !errorLevel! neq 0 (
        echo [setup] Downloading App Installer from Microsoft...
        powershell -NoProfile -ExecutionPolicy Bypass -Command ^
          "$ErrorActionPreference='Stop'; try { $o = Join-Path $env:TEMP 'AppInstaller.msixbundle'; Invoke-WebRequest -Uri 'https://aka.ms/getwinget' -OutFile $o; Add-AppxPackage $o; Write-Host '   App Installer installed.' } catch { Write-Host '   Could not auto-install winget:' $_.Exception.Message }"
        rem refresh PATH so winget is callable this session
        for /f "delims=" %%P in ('powershell -NoProfile -Command "[Environment]::GetEnvironmentVariable('Path','Machine') + ';' + [Environment]::GetEnvironmentVariable('Path','User')"') do set "PATH=%%P"
    )
)
where winget >nul 2>&1 && (echo [setup] winget OK) || (echo [warn] winget still unavailable - winget steps will be skipped.)

rem -- Pre-flight: ensure Chocolatey is available ---------------------------
:after_winget_preflight
if "%DASHBOARD_SKIP_APPS%"=="1" goto :after_other_app_preflight
if "%DASHBOARD_SKIP_OTHER_APPS%"=="1" goto :after_other_app_preflight
rem Chocolatey lives in ProgramData and needs administrator rights.
if "%USER_MODE%"=="1" goto :after_choco_preflight
where choco >nul 2>&1
if %errorLevel% neq 0 (
    echo [setup] Chocolatey not found, installing...
    powershell -NoProfile -ExecutionPolicy Bypass -Command ^
      "Set-ExecutionPolicy Bypass -Scope Process -Force; [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor 3072; iex ((New-Object System.Net.WebClient).DownloadString('https://community.chocolatey.org/install.ps1'))"
    rem refresh PATH so choco is callable this session
    for /f "delims=" %%P in ('powershell -NoProfile -Command "[Environment]::GetEnvironmentVariable('Path','Machine') + ';' + [Environment]::GetEnvironmentVariable('Path','User')"') do set "PATH=%%P"
)
where choco >nul 2>&1 && (echo [setup] Chocolatey OK) || (echo [warn] Chocolatey still unavailable - choco steps will be skipped.)

rem -- Quieten Chocolatey download progress (topgrade calls choco without
rem    --no-progress, which otherwise spams thousands of progress lines into
rem    the log). This is a one-time global choco setting.
where choco >nul 2>&1 && choco feature disable -n=showDownloadProgress >nul 2>&1
:after_choco_preflight

rem -- wsl.exe writes UTF-16 when redirected, which lands in the UTF-8 log as
rem    "C h e c k i n g   f o r   u p d a t e s". WSL_UTF8 makes it emit UTF-8.
set "WSL_UTF8=1"

rem -- Ensure topgrade is installed -----------------------------------------
rem    topgrade only covers language tools and extensions, so a missing or
rem    broken topgrade skips the topgrade step (TG_OK=0) and the rest of the
rem    run goes on. Without administrator rights winget cannot install its
rem    dependency, the Visual C++ runtime (machine-wide installer only):
rem    on a fresh PC the user-scope install failed, and with
rem    --skip-dependencies topgrade.exe would not start (0xC0000135, missing
rem    DLL). That aborted the whole no-admin run after 15 s with nothing
rem    updated (fresh VM, 2026-11-28).
set "TG_OK=1"
set "WG_SCOPE="
if "%USER_MODE%"=="1" set "WG_SCOPE=--scope user --skip-dependencies"
where topgrade >nul 2>&1
if %errorLevel% neq 0 (
    echo [setup] topgrade not found, installing via winget...
    winget install --id=topgrade-rs.topgrade -e --accept-source-agreements --accept-package-agreements --silent %WG_SCOPE%
    if !errorLevel! neq 0 if "%USER_MODE%"=="0" (
        where choco >nul 2>&1
        if !errorLevel! equ 0 (
            echo [setup] winget could not install topgrade, trying Chocolatey...
            choco install topgrade -y --no-progress
        )
    )
    rem refresh PATH so topgrade is callable in this session
    for /f "delims=" %%P in ('powershell -NoProfile -Command "[Environment]::GetEnvironmentVariable('Path','Machine') + ';' + [Environment]::GetEnvironmentVariable('Path','User')"') do set "PATH=%%P"
)
topgrade --version >nul 2>&1
if %errorLevel% neq 0 set "TG_OK=0"
if "%TG_OK%"=="0" (
    set "UPKEEP_NO_TOPGRADE=1"
    if "%USER_MODE%"=="1" (
        echo [warn] topgrade can't run: it needs the Microsoft Visual C++ runtime, which only an administrator can install. Language tools and extensions are skipped; everything else still updates.
    ) else (
        echo [warn] topgrade could not be installed or does not start. Language tools and extensions are skipped; everything else still updates.
    )
)

rem -- Ensure PSWindowsUpdate is installed (topgrade uses it) ----------------
:after_other_app_preflight
if not "%DASHBOARD_SKIP_WINUPDATE%"=="1" powershell -NoProfile -ExecutionPolicy Bypass -Command ^
  "if (-not (Get-Module -ListAvailable PSWindowsUpdate)) { Install-PackageProvider NuGet -Force | Out-Null; Set-PSRepository PSGallery -InstallationPolicy Trusted -ErrorAction SilentlyContinue; Install-Module PSWindowsUpdate -Force -Scope AllUsers }"

rem -- Apply pins (idempotent, ignores already-pinned errors) ---------------
rem    A pin stops a package receiving updates INCLUDING SECURITY UPDATES.
rem    Two different reasons appear below, and the difference matters:
rem
rem      * Adobe Acrobat Reader is pinned BY CHOICE. Acrobat is a browser-
rem        adjacent PDF renderer and a regular target for exploited CVEs, so
rem        pinning it means running knowingly-outdated software until you
rem        unpin or update it another way. This is the project author's
rem        preference; if you are not them, decide for yourself. Remove these
rem        lines, or manage them from the GUI's Pins tab.
rem          winget pin remove --id Adobe.Acrobat.Reader.64-bit
rem          choco  pin remove -n=adobereader
rem
rem      * MiKTeX and Heroic are pinned because their UPDATERS ARE BROKEN --
rem        pinning removes a guaranteed per-run failure and costs nothing.
rem
rem    NOTE for editors: the GUI's Pins tab rewrites this whole section as a
rem    flat list (see gui/src/pins.rs write_pins), so do NOT wrap these in an
rem    `if` gate -- the first save from the GUI would drop it and silently
rem    re-enable whatever the gate was protecting. Ship-or-don't-ship is the
rem    only reliable control here. These comments are also lost on first save.
echo [pins] Pinning packages in winget and chocolatey...
where winget >nul 2>&1 && (
    rem Preference pins - see the security note above.
    winget pin add --id Adobe.Acrobat.Reader.64-bit --accept-source-agreements >nul 2>&1
    winget pin add --id Adobe.Acrobat.Reader.32-bit --accept-source-agreements >nul 2>&1
    winget pin add --id Adobe.Acrobat.Pro          --accept-source-agreements >nul 2>&1
    rem MiKTeX's winget installer pops a setup window every run and never
    rem actually bumps the tracked version. Pin it; MiKTeX updates its own
    rem packages via topgrade's miktex step. Unpin to update core manually:
    rem   winget pin remove --id MiKTeX.MiKTeX
    winget pin add --id MiKTeX.MiKTeX              --accept-source-agreements >nul 2>&1
    rem Heroic's winget upgrade fails with "install technology is different"
    rem and needs a manual uninstall+reinstall to fix - not worth automating
    rem for an infrequent game launcher update. Pinned so it's skipped cleanly.
    rem Unpin to update manually: winget pin remove --id HeroicGamesLauncher.HeroicGamesLauncher
    winget pin add --id HeroicGamesLauncher.HeroicGamesLauncher --accept-source-agreements >nul 2>&1
)
where choco >nul 2>&1 && (
    rem Preference pins - see the security note above.
    choco pin add -n=adobereader              >nul 2>&1
    choco pin add -n=adobe-acrobat-reader-dc  >nul 2>&1
    choco pin add -n=adobeair                 >nul 2>&1
)

rem -- Prevent Discord from adding itself to Windows startup ----------------
rem    Discord re-adds its autostart entry every time it launches or
rem    self-updates, so this runs TWICE: once here, and again after the
rem    launcher step near the end (which is the run that actually sticks).
rem    See steps\Disable-DiscordAutostart.ps1 - it covers the machine-wide
rem    HKLM\WOW6432Node Squirrel entry too, not just the per-user one. That
rem    machine entry is why it kept coming back, and why Discord could open
rem    twice at logon.
rem    Not when the user left the apps out of this run.
if not "%DASHBOARD_SKIP_APPS%"=="1" (
echo [discord] Disabling Discord run-at-startup...
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0steps\Disable-DiscordAutostart.ps1"
)

rem -- Reboot safety: enforce outside the editable preference pin section.
if not "%DASHBOARD_SKIP_APPS%"=="1" (
    powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0steps\Set-UpdateSafety.ps1"
    if errorlevel 1 (
        echo [error] Could not enforce reboot safety. Updates stopped.
        powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0steps\Manage-EngineLock.ps1" -Action Release
        (set "ABORT_RC=1" & goto :abort_exit)
    )
)

rem -- Write topgrade config (dedicated file, overwritten each run) ---------
rem    Used via --config so an existing %APPDATA%\topgrade.toml can't override
rem    it. App launching is done by THIS bat (below), not topgrade pre/post
rem    commands, to avoid nested pwsh/powershell variable-expansion bugs.
set "TGDIR=%LOCALAPPDATA%\SystemUpdate"
set "TGCONF=%TGDIR%\topgrade.toml"
rem    TGCONF/LOGFILE derive from %LOCALAPPDATA% and %USERPROFILE%, so they
rem    carry the account name -- and Windows allows an apostrophe in that.
rem    These paths get pasted into SINGLE-QUOTED PowerShell literals further
rem    down, where a bare ' ends the string and breaks the whole -Command
rem    block, so pre-double it here the way PowerShell expects. Use the _PS
rem    variants ONLY inside single quotes; the plain ones stay correct for
rem    batch redirection and "..."-quoted arguments.
set "TGCONF_PS=%TGCONF:'=''%"
if not exist "%TGDIR%" mkdir "%TGDIR%" >nul 2>&1
rem Per-run "needs a manual update" reports (steps\Show-ManualUpdates.ps1).
rem A step that is skipped this run must not resurface last run's list.
del "%LOCALAPPDATA%\Upkeep\Reports\manual-updates-*.json" >nul 2>&1
echo [setup] Writing topgrade config...
>"%TGCONF%" (
    echo # Topgrade config - generated by SystemUpdate_Topgrade.bat
    echo # Regenerated every run - edit the .bat, not this file.
    echo.
    echo [misc]
    echo assume_yes = true
    rem topgrade 18 removed no_retry and skip_notify; these names work since 17.0.
    echo ask_retry = false
    echo cleanup = true
    echo set_title = false
    echo notify_end = "never"
    rem ollama is disabled: it "ollama pull"s every LOCAL model to refresh it,
    rem sequentially, with no way to filter which ones. On a machine with many
    rem multi-GB models this can run for a very long time and looks like a
    rem hang. Update ollama models manually when you want to: ollama pull <model>
    rem Store and Windows servicing have their own steps below. Disable
    rem both here to avoid duplicate work and honor the category skip flags.
    rem claude_code and codex too: steps\Update-AiClis.ps1 updates Claude Code
    rem and Codex through whichever channel installed them, and topgrade ran
    rem "claude update" / "codex update" a second time on every run.
    rem Steps that replace a binary winget may own (self_update, tailscale,
    rem wsl_update, uv, antigravity_cli) are disabled per run by
    rem steps\Protect-InUsePackages.ps1 when winget tracks that app. claude_code_plugins stays on; nothing else
    rem updates the plugin marketplaces. skills: steps\Update-AgentSkills.ps1 runs
    rem the skills CLI, which stops at the first skill its security audit blocks.
    rem User mode adds the steps that need administrator rights.
    if "%USER_MODE%"=="1" (
    echo disable = ["containers", "node", "pipx", "winget", "ollama", "microsoft_store", "system", "claude_code", "codex", "skills", "chocolatey", "wsl_update", "tailscale", "microsoft_office", "powershell"]
    ) else (
    echo disable = ["containers", "node", "pipx", "winget", "ollama", "microsoft_store", "system", "claude_code", "codex", "skills"]
    )
    echo.
    echo [windows]
    echo accept_all_updates = true
    echo updates_auto_reboot = "no"
)
echo [setup] Config written to %TGCONF%

rem -- Logging --------------------------------------------------------------
set "LOGDIR=%USERPROFILE%\Documents\SystemUpdateLogs"
if not exist "%LOGDIR%" mkdir "%LOGDIR%" >nul 2>&1

rem Keep only the most recent 20 logs so this folder doesn't grow forever.
powershell -NoProfile -Command ^
  "Get-ChildItem -Path '%LOGDIR%' -Filter 'Topgrade_*.log' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -Skip 20 | Remove-Item -Force -ErrorAction SilentlyContinue"

for /f "delims=" %%I in ('powershell -NoProfile -Command "Get-Date -Format yyyyMMdd_HHmmss"') do set "STAMP=%%I"
set "LOGFILE=%LOGDIR%\Topgrade_%STAMP%.log"
rem See the TGCONF_PS note above: same escaping, same single-quote-only use.
set "LOGFILE_PS=%LOGFILE:'=''%"

echo.
echo [run] Starting topgrade. Log: %LOGFILE%
echo.

rem -- Launch game/download clients (they self-update) ----------------------
rem    Steam and JDownloader are no longer launched here - they have dedicated
rem    update steps below (steps\Update-SteamGames.ps1 needs Steam CLOSED to
rem    patch manifests, and steps\Update-JDownloader.ps1 needs JD closed for
rem    the bounded -update pass).
rem    They start minimized / to tray and are pushed back down if they pop a
rem    window anyway - see steps\Start-Launchers.ps1.
if not "%DASHBOARD_SKIP_APPS%"=="1" if not "%DASHBOARD_SKIP_OTHER_APPS%"=="1" (
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0steps\Start-Launchers.ps1" -Only Epic
rem There is no summary row for launchers, so surface a failure as a [warn]
rem line - the dashboard colours those amber - rather than dropping it.
if not "!errorLevel!"=="0" echo [warn] Some game clients could not be started - see the [launch] lines above.
)

rem -- Independent clients: started HERE, in parallel with everything below --
rem    Store, JDownloader and Steam touch none of the package managers: the
rem    Store step uses the MDM scan and AppX, JDownloader runs its own Java
rem    updater, Steam patches its own manifests. Nothing in that lane calls
rem    winget, choco or msiexec, so there is no installer contention with the
rem    serial lane below - and Steam's game downloads are usually the longest
rem    part of a run. Waiting for them AFTER the package managers (as this
rem    used to) simply added their time to the total.
rem    `start /b` keeps the worker a child of THIS cmd, so it stays inside the
rem    engine's process tree and the dashboard's Stop still kills it. The lane
rem    is joined further down, before the summary is printed.
set "CLIENT_RESULTS=%TGDIR%\client-results.txt"
set "CLIENT_PIDFILE=%TGDIR%\client-lane.pid"
del "%CLIENT_RESULTS%" "%CLIENT_PIDFILE%" 2>nul
start "" /b powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0steps\Invoke-ClientUpdates.ps1" -ResultFile "%CLIENT_RESULTS%" -LogFile "%LOGFILE%" -PidFile "%CLIENT_PIDFILE%"

rem -- Winget upgrades (handled here, not topgrade, so we can pass
rem    --disable-interactivity for maximum unattended behavior). Honors the
rem    pins set above. --silent asks each installer to run quietly;
rem    a few installers (e.g. MiKTeX) still show their own UI regardless - pin
rem    those with: winget pin add --id <Id>
rem    steps\Update-WingetApps.ps1 wraps the upgrade with a before/after
rem    snapshot so packages that silently refuse to move are NAMED with the
rem    reason, instead of vanishing into the log while this step reports "ok".
rem    The usual reason is UPDATE_NOT_APPLICABLE (0x8A15002B) - the manifest's
rem    installer doesn't match how the app is installed here (user-scope
rem    install, or the app self-updates so winget's tracked version never
rem    moves). That is not a broken winget and not a transient failure.
set "EXPLICIT_LIST=%TEMP%\sysupd_explicit_ids.txt"
del "%EXPLICIT_LIST%" 2>nul
set "WINGET_STATUS=skipped"
if not "%DASHBOARD_SKIP_APPS%"=="1" (
set "WINGET_STATUS=ok"
del "%TGDIR%\topgrade-quick-args.txt" "%TGDIR%\topgrade-quick-exit.txt" 2>nul
rem    -TopgradeConfig: topgrade's quick steps (language tools, gh, MiKTeX)
rem    run alongside winget; the topgrade run below skips them.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0steps\Update-WingetApps.ps1" -LogFile "%LOGFILE%" -TopgradeConfig "%TGCONF%" -ExplicitListPath "%EXPLICIT_LIST%"
rem 3 = everything winget can update was updated; the rest can't be updated
rem unattended here and is listed at the end of the run - not an error.
if "!errorLevel!"=="2" (set "WINGET_STATUS=skipped") else if "!errorLevel!"=="3" (set "WINGET_STATUS=ok - some apps need a manual update") else if "!errorLevel!"=="4" (set "WINGET_STATUS=ok - some apps finish at the next restart") else if not "!errorLevel!"=="0" set "WINGET_STATUS=error"
)

rem -- Claude Code and Codex CLI, whatever installed them --------------------
rem    npm globals are not touched by topgrade here (its "node" step is
rem    disabled) and the native/standalone installs only update through their
rem    own `update` command, so neither moved before this step existed.
rem    It also runs with "other updaters" off: then it only moves a tool to
rem    the install method chosen under Confirm updates (settings.json
rem    AiCliChannels) and exits 4 when there was nothing to move.
set "AICLI_STATUS=skipped"
if not "%DASHBOARD_SKIP_APPS%"=="1" (
set "AICLI_STATUS=ok"
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0steps\Update-AiClis.ps1" -LogFile "%LOGFILE%"
if "!errorLevel!"=="2" (set "AICLI_STATUS=not installed") else if "!errorLevel!"=="3" (set "AICLI_STATUS=ok - manual update listed above") else if "!errorLevel!"=="4" (set "AICLI_STATUS=skipped") else if not "!errorLevel!"=="0" set "AICLI_STATUS=error"
)

rem -- Packages winget lists as needing "explicit targeting" (separate from
rem    pins - it's how some publishers declare their manifest) are offered
rem    one by one at the very end. Update-WingetApps.ps1 writes their ids to
rem    EXPLICIT_LIST from its own inventory; a second full `winget upgrade`
rem    scan here used to cost 10-20 s per run.

rem -- Run topgrade (with a watchdog timeout) -------------------------------
rem    No -k: that flag adds topgrade's interactive (R)eboot/(P)oweroff/
rem    (S)hell/(Q)uit prompt at the end, which would block the steps below
rem    (Windows Update, EA guard, app launches). The bat's own pause at the
rem    end keeps the window open instead.
rem    --config forces our settings regardless of any existing user config.
rem    TOPGRADE_TIMEOUT_MIN: if topgrade itself hangs on some step we didn't
rem    anticipate (slow download, stuck installer, etc.), kill it after this
rem    many minutes so the rest of the script (Windows Update, app launches)
rem    still runs instead of the whole thing being stuck forever.
rem    The wrapper ends with an explicit `exit $code` carrying topgrade's own
rem    exit status. Without it, %errorLevel% would be whatever the LAST
rem    statement set - previously `Remove-Item`, which reports failure when the
rem    raw files are already gone, painting a clean run as "exit code 1".
rem    NOTE: these two sets must stay OUTSIDE the if-block below. %VAR% inside
rem    a parenthesized block expands at parse time (before the set runs), which
rem    would turn WaitForExit(%TOPGRADE_TIMEOUT_MIN% * 60000) into a PowerShell
rem    parse error and silently skip topgrade entirely.
rem    steps\Invoke-Topgrade.ps1 streams topgrade's output line by line (with
rem    a "still running" heartbeat) instead of collecting it and printing it
rem    only after topgrade exits - up to TOPGRADE_TIMEOUT_MIN silent minutes,
rem    lost entirely if the run was stopped. It exits with topgrade's own
rem    status (1 on timeout), so RC below reflects topgrade, not the wrapper.
set "TOPGRADE_TIMEOUT_MIN=45"
rem Windows Update and the agent skills step (:start_skills and
rem :start_winupdate at the end of this file) start next to topgrade when Hold
rem finds nothing that could clash with them, and after it otherwise.
set "SKILLS_STATUS=skipped"
set "SKILLS_PIDFILE=%TGDIR%\skills-step.pid"
set "SKILLS_RESULT=%TGDIR%\skills-step.txt"
set "WU_STATUS=skipped"
set "WU_PIDFILE=%TGDIR%\winupdate-step.pid"
set "WU_RESULT=%TGDIR%\winupdate-step.txt"
del "%SKILLS_PIDFILE%" "%SKILLS_RESULT%" "%WU_PIDFILE%" "%WU_RESULT%" "%TGDIR%\background-ok.txt" 2>nul
if "%TG_OK%"=="1" if not "%DASHBOARD_SKIP_APPS%"=="1" if not "%DASHBOARD_SKIP_OTHER_APPS%"=="1" (
echo.
echo [topgrade] Running topgrade ^(limit %TOPGRADE_TIMEOUT_MIN% min^)...
rem Git for Windows' installer aborts (exit 1) while anything from its folder
rem runs, failing the whole Chocolatey step. Hold it back for this run instead.
rem It also writes topgrade-extra-args.txt (e.g. "--disable uv" while uv-run
rem servers hold uv's cache). !TG_EXTRA!, not %TG_EXTRA%: inside this block a
rem %VAR% would expand before the file is read.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0steps\Protect-InUsePackages.ps1" -Action Hold
set "TG_EXTRA="
if exist "%TGDIR%\topgrade-extra-args.txt" set /p TG_EXTRA=<"%TGDIR%\topgrade-extra-args.txt"
set "TG_QUICK="
if exist "%TGDIR%\topgrade-quick-args.txt" set /p TG_QUICK=<"%TGDIR%\topgrade-quick-args.txt"
if exist "%TGDIR%\background-ok.txt" (
    call :start_skills
    call :start_winupdate
)
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0steps\Invoke-Topgrade.ps1" -ConfigPath "%TGCONF%" -LogFile "%LOGFILE%" -TimeoutMin %TOPGRADE_TIMEOUT_MIN% -ExtraArguments "!TG_EXTRA! !TG_QUICK!"
)

if not "%DASHBOARD_SKIP_APPS%"=="1" (set "RC=!errorLevel!") else (set "RC=0")
if "%TG_OK%"=="0" set "RC=0"
rem A failed quick step (run alongside winget) still shows in the topgrade row.
set "TG_QUICK_RC=0"
if exist "%TGDIR%\topgrade-quick-exit.txt" set /p TG_QUICK_RC=<"%TGDIR%\topgrade-quick-exit.txt"
if "!RC!"=="0" if not "!TG_QUICK_RC!"=="0" set "RC=!TG_QUICK_RC!"
if "%DASHBOARD_SKIP_APPS%"=="1" goto :after_choco_release
if "%DASHBOARD_SKIP_OTHER_APPS%"=="1" goto :after_choco_release
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0steps\Protect-InUsePackages.ps1" -Action Release
:after_choco_release
if "%DASHBOARD_SKIP_OTHER_APPS%"=="1" set "RC=0"

rem -- Agent skills (~\.claude\skills) ---------------------------------------
rem    topgrade's gh skill step only updates skills that record their GitHub
rem    source; steps\Update-AgentSkills.ps1 gives the rest one (gh, git or
rem    graphify's installer) per skill-sources.json and settings.json.
rem    Runs in the background during Windows Update, which shares nothing with
rem    it, and is joined below. It starts after uv upgraded graphify's package,
rem    and after Chocolatey when that may replace Git.
if "%SKILLS_STATUS%"=="skipped" call :start_skills

rem -- Windows Update (explicit, with a watchdog timeout) -------------------
rem    topgrade folds Windows Update into its "system" step, which it
rem    silently SKIPS on this machine. So we run it directly via
rem    PSWindowsUpdate (installed earlier). This is the reliable path.
rem    Same watchdog pattern as topgrade above: a stuck scan/download
rem    shouldn't block the rest of the script (EA guard, app launches)
rem    forever. Runs as a background job so Stop-Job reliably tears down
rem    its own worker process.
if "%WU_STATUS%"=="skipped" call :start_winupdate
if not "%WU_STATUS%"=="running" goto :after_winupdate_join
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0steps\Wait-BackgroundStep.ps1" -PidFile "%WU_PIDFILE%" -LogFile "%LOGFILE%" -Tag winupdate -What "Windows update" -StartGraceSec 30 -TimeoutSec 2700
set "WU_RC=1"
if exist "%WU_RESULT%" set /p WU_RC=<"%WU_RESULT%"
set "WU_STATUS=error"
if "%WU_RC%"=="0" set "WU_STATUS=ok"
if "%WU_RC%"=="2" set "WU_STATUS=skipped"
:after_winupdate_join

rem -- Windows feature update (26H2 enablement package) ---------------------
rem    Runs AFTER Windows Update on purpose: the enablement package needs a
rem    floor cumulative update, and it refuses to apply while a restart is
rem    pending, so the quality updates above have to settle first. It also
rem    must not race winget/choco installers, which is why it is not one of
rem    the parallel client workers below.
rem    Exit codes: 0 ok, 1 error, 2 not applicable, 3 ok but needs a restart,
rem    4 needs a manual update (the prerequisite was not offered; listed at the end).
set "FU_STATUS=skipped"
rem    FU_TIMEOUT_MIN must be set OUTSIDE the block - see the topgrade note above.
set "FU_TIMEOUT_MIN=90"
if not "%DASHBOARD_SKIP_FEATUREUPDATE%"=="1" (
echo.
echo [featureupdate] Checking for a Windows feature update (26H2^)...
set "FU_STATUS=ok"
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0steps\Invoke-FeatureUpdate.ps1" -LogFile "%LOGFILE%" -TimeoutMin %FU_TIMEOUT_MIN%
if "!errorLevel!"=="2" (set "FU_STATUS=skipped") else if "!errorLevel!"=="3" (set "FU_STATUS=ok - restart required") else if "!errorLevel!"=="4" (set "FU_STATUS=ok - needs a manual update") else if not "!errorLevel!"=="0" set "FU_STATUS=error"
)

rem -- Join the agent skills step ---------------------------------------------
if not "%SKILLS_STATUS%"=="running" goto :after_skills_join
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0steps\Wait-BackgroundStep.ps1" -PidFile "%SKILLS_PIDFILE%" -LogFile "%LOGFILE%" -Tag skills -What "agent skills update" -StartGraceSec 30 -TimeoutSec 2400
set "SKILLS_RC=1"
if exist "%SKILLS_RESULT%" set /p SKILLS_RC=<"%SKILLS_RESULT%"
set "SKILLS_STATUS=error"
if "%SKILLS_RC%"=="0" set "SKILLS_STATUS=ok"
if "%SKILLS_RC%"=="2" set "SKILLS_STATUS=skipped"
if "%SKILLS_RC%"=="3" set "SKILLS_STATUS=ok - some need attention"
:after_skills_join

rem -- Join the client lane started before the package managers -------------
rem    Its results are only read here, so a status line can never be printed
rem    before the worker that produces it has exited.
set "EA_STATUS=skipped"
set "STORE_STATUS=error"
set "JD_STATUS=error"
set "STEAM_STATUS=error"
set "GHUB_STATUS=error"
set "RUSTDESK_STATUS=error"
set "CLIENT_WAIT_SEC=4200"
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0steps\Wait-BackgroundStep.ps1" -PidFile "%CLIENT_PIDFILE%" -LogFile "%LOGFILE%" -Tag clients -StartGraceSec 30 -TimeoutSec %CLIENT_WAIT_SEC%
if exist "%CLIENT_RESULTS%" for /f "usebackq tokens=1,2 delims==" %%A in ("%CLIENT_RESULTS%") do set "%%A=%%B"

rem -- Launch Discord and Battle.net (after updates) ------------------------
rem    Steam is deliberately absent here: the Steam step above already
rem    relaunched it with -silent after patching its manifests.
if not "%DASHBOARD_SKIP_APPS%"=="1" if not "%DASHBOARD_SKIP_OTHER_APPS%"=="1" (
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0steps\Start-Launchers.ps1" -Only Discord,Battlenet -SettleSec 12
if not "!errorLevel!"=="0" echo [warn] Some chat clients could not be started - see the [launch] lines above.
)

rem -- Re-disable Discord autostart (AFTER it was launched) -----------------
rem    Launching Discord makes it put its Run entry back, so the pass at the
rem    top of this script is always undone by the launch above. This is the
rem    one that sticks - do not remove it or reorder it before the launch.
if not "%DASHBOARD_SKIP_APPS%"=="1" if not "%DASHBOARD_SKIP_OTHER_APPS%"=="1" (
echo [discord] Re-checking Discord run-at-startup after launch...
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0steps\Disable-DiscordAutostart.ps1"
)

rem -- Startup choices made in Upkeep, after the updates -------------------
rem    Installers turn their own startup items back on (a winget update of
rem    Tailscale set its service back to Automatic, 2026-11-13).
rem    steps\Restore-StartupChoices.ps1 puts back what was turned off on the
rem    Startup and Services page (LOCALAPPDATA\Upkeep\startup-choices.json).
rem    Services and machine-wide startup items need administrator rights.
if "%USER_MODE%"=="0" powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0steps\Restore-StartupChoices.ps1" -LogFile "%LOGFILE%"

rem -- Summary --------------------------------------------------------------
if "%DASHBOARD_SKIP_APPS%"=="1" (
    set "TOPGRADE_STATUS=skipped"
) else (
    rem Failures must remain visible in the category and process exit status.
    if !RC! equ 0 (set "TOPGRADE_STATUS=ok") else (set "TOPGRADE_STATUS=error - see log, exit !RC!")
)
if "%DASHBOARD_SKIP_OTHER_APPS%"=="1" set "TOPGRADE_STATUS=skipped"
if "%TG_OK%"=="0" if not "%DASHBOARD_SKIP_APPS%"=="1" if not "%DASHBOARD_SKIP_OTHER_APPS%"=="1" set "TOPGRADE_STATUS=skipped - topgrade unavailable, see [warn] above"

rem -- NVIDIA driver: check only, unless DASHBOARD_NVIDIA=1 --------------------
rem    Nothing else here updates the GPU driver. steps\Check-NvidiaDriver.ps1
rem    asks NVIDIA for the newest Game Ready driver (no download) and lists a
rem    newer one at the end; the dashboard offers NVCleanstall for it.
rem    With DASHBOARD_NVIDIA=1 (the Update page's NVIDIA driver box) it installs
rem    the newer driver. Last step: the screen goes blank while it installs.
set "NVIDIA_STATUS=skipped"
if "%USER_MODE%"=="1" set "DASHBOARD_NVIDIA="
if "%DASHBOARD_NVIDIA%"=="1" (
    powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0steps\Check-NvidiaDriver.ps1" -LogFile "%LOGFILE%" -Install
    set "NV_RC=!errorLevel!"
    set "NVIDIA_STATUS=error - see log, exit !NV_RC!"
    if "!NV_RC!"=="0" set "NVIDIA_STATUS=ok"
    if "!NV_RC!"=="3010" set "NVIDIA_STATUS=ok - restart to finish"
    if "!NV_RC!"=="4" set "NVIDIA_STATUS=skipped - newest driver does not cover this card"
    if "!NV_RC!"=="2" set "NVIDIA_STATUS=skipped - no NVIDIA card, or NVIDIA not reachable"
) else if not "%DASHBOARD_SKIP_APPS%"=="1" (
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0steps\Check-NvidiaDriver.ps1" -LogFile "%LOGFILE%"
if "!errorLevel!"=="0" set "NVIDIA_STATUS=checked"
)
for /f "delims=" %%I in ('powershell -NoProfile -Command "$s=Get-Date '%RUN_START%'; ((Get-Date)-$s).ToString('hh\:mm\:ss')"') do set "RUN_DURATION=%%I"

rem Apps that need a manual update, with the reason and the fix. Printed
rem before the summary: the dashboard closes the engine shortly after it.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0steps\Show-ManualUpdates.ps1"

echo.
echo ========================================
echo   Summary  (duration: %RUN_DURATION%)
echo ----------------------------------------
echo   winget          : %WINGET_STATUS%
echo   AI CLIs         : %AICLI_STATUS%
echo   Agent skills    : %SKILLS_STATUS%
echo   topgrade        : %TOPGRADE_STATUS%
echo   Windows Update  : %WU_STATUS%
echo   Feature update  : %FU_STATUS%
echo   Store           : %STORE_STATUS%
echo   Steam games     : %STEAM_STATUS%
echo   JDownloader     : %JD_STATUS%
echo   G HUB           : %GHUB_STATUS%
echo   RustDesk        : %RUSTDESK_STATUS%
echo   NVIDIA driver   : %NVIDIA_STATUS%
echo   EA app          : %EA_STATUS%
echo ----------------------------------------
echo   Log: %LOGFILE%
echo ========================================

rem -- Offer to update packages that need explicit targeting ---------------
rem    These are NOT pinned/excluded on purpose - winget's manifest for them
rem    just requires --id targeting instead of --all.
if exist "%EXPLICIT_LIST%" (
    echo.
    echo ----------------------------------------
    echo   The following packages need explicit targeting to update:
    for /f "usebackq delims=" %%N in ("%EXPLICIT_LIST%") do echo     - %%N
    echo ----------------------------------------
    rem 20s timeout, defaults to No, so an unattended run doesn't block here.
    rem    Under the dashboard there is no console input handle, and `choice`
    rem    reacts to that the same way `timeout` does - it prints "ERROR: Input
    rem    redirection is not supported" to stderr and exits immediately. Skip
    rem    the prompt entirely there and take the same default it would (No).
    if "%INTERACTIVE%"=="0" (
        echo   Skipping the prompt - run the .bat directly to update these.
        goto :skip_explicit
    )
    choice /C YN /N /T 20 /D N /M "Update these now? (Y/N): "
    if errorlevel 2 goto :skip_explicit
    if errorlevel 1 (
        for /f "usebackq delims=" %%N in ("%EXPLICIT_LIST%") do (
            echo.
            if "%%N"=="Anaconda.Anaconda3" (
                call :update_conda "Anaconda3" "%LOCALAPPDATA%\anaconda3\condabin\conda.bat" "%USERPROFILE%\anaconda3\condabin\conda.bat"
            ) else if "%%N"=="Anaconda.Miniconda3" (
                call :update_conda "Miniconda3" "%USERPROFILE%\miniconda3\condabin\conda.bat" "%LOCALAPPDATA%\miniconda3\condabin\conda.bat"
            ) else (
                echo [explicit] Updating %%N ...
                winget upgrade --id "%%N" --silent --accept-source-agreements --accept-package-agreements
                if errorlevel 1 echo [explicit] %%N could not be updated via winget ^(publisher restriction or install-technology change^).
            )
        )
    )
    :skip_explicit
    del "%EXPLICIT_LIST%" 2>nul
)
goto :after_conda_fn

rem -- Anaconda/Miniconda: winget refuses to upgrade these packages
rem    ("cannot be upgraded using WinGet. Please use the method provided
rem    by the publisher"). The publisher's own method is:
rem      conda update -n base -c defaults conda
rem    Tries each candidate condabin path until one exists.
:update_conda
setlocal
set "CONDA_LABEL=%~1"
set "CONDA_BAT="
if exist "%~2" set "CONDA_BAT=%~2"
if not defined CONDA_BAT if exist "%~3" set "CONDA_BAT=%~3"
if not defined CONDA_BAT (
    echo [explicit] %CONDA_LABEL%: conda.bat not found in expected locations, skipping.
    endlocal & goto :eof
)
echo [explicit] Updating %CONDA_LABEL% via conda ^(publisher method^)...
call "%CONDA_BAT%" update -n base -c defaults conda -y
if errorlevel 1 (
    echo [explicit] %CONDA_LABEL% conda update reported an error - check output above.
) else (
    echo [explicit] %CONDA_LABEL% conda update finished.
)
endlocal & goto :eof
:after_conda_fn

rem -- Completion toast notification -----------------------------------------
rem    Lets you know the run is done without needing to watch the window.
rem    Skipped under the dashboard: the GUI sends its own toast from the
rem    parsed summary, so firing this one too produced TWO notifications that
rem    could disagree - this one used an exact "ok" match, so it cried
rem    "finished with issues" whenever topgrade was merely skipped.
rem    Any status in the "ok" family (including "ok - some steps failed")
rem    counts as a clean finish here, matching the GUI's own rule.
set "TOAST_TITLE=System Update finished with issues"
if "%TOPGRADE_STATUS%"=="ok" set "TOAST_TITLE=System Update finished"
if "%TOPGRADE_STATUS%"=="skipped" set "TOAST_TITLE=System Update finished"
if "!TOPGRADE_STATUS:~0,3!"=="ok " set "TOAST_TITLE=System Update finished"
if "%INTERACTIVE%"=="1" powershell -NoProfile -Command ^
  "try {" ^
  "  [Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime] | Out-Null;" ^
  "  [Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom.XmlDocument, ContentType = WindowsRuntime] | Out-Null;" ^
  "  $body = 'winget: %WINGET_STATUS%  |  topgrade: %TOPGRADE_STATUS%  |  WU: %WU_STATUS%  |  26H2: %FU_STATUS%  |  Store: %STORE_STATUS%  |  Steam: %STEAM_STATUS%  |  JD: %JD_STATUS%  |  EA: %EA_STATUS%';" ^
  "  $xml = [Windows.Data.Xml.Dom.XmlDocument]::new();" ^
  "  $xml.LoadXml(('<toast><visual><binding template=\"ToastGeneric\"><text>{0}</text><text>{1}</text></binding></visual></toast>' -f '%TOAST_TITLE%', $body));" ^
  "  $toast = [Windows.UI.Notifications.ToastNotification]::new($xml);" ^
  "  [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier('SystemUpdateTopgrade').Show($toast);" ^
  "} catch {}"

rem Release the single-instance lock BEFORE the closing countdown: the GUI
rem watchdog may stop the process during the countdown.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0steps\Manage-EngineLock.ps1" -Action Release
rem The countdown only makes sense for a double-clicked run. Under the
rem dashboard, exit straight away: `timeout` can't run without a console
rem input handle, and exiting cleanly beats being killed by the watchdog.
if "%INTERACTIVE%"=="1" (
    echo.
    echo This window will close in 60 seconds (press a key to close now^)...
    timeout /t 60 >nul
)
rem Return failure when a selected step failed; the summary keeps the details.
set "FINAL_RC=0"
for %%S in ("%WINGET_STATUS%" "%AICLI_STATUS%" "%SKILLS_STATUS%" "%GHUB_STATUS%" "%RUSTDESK_STATUS%" "%TOPGRADE_STATUS%" "%WU_STATUS%" "%FU_STATUS%" "%STORE_STATUS%" "%JD_STATUS%" "%STEAM_STATUS%" "%NVIDIA_STATUS%") do (
    for /f "tokens=1" %%E in ("%%~S") do if /i "%%E"=="error" set "FINAL_RC=1"
)
exit /b %FINAL_RC%

rem -- Early exits ----------------------------------------------------------
rem    "cmd /c engine.bat" returns 0 for an exit /b 1 made inside nested
rem    parenthesized blocks, so an aborted run looked successful (fresh VM,
rem    2026-11-28). Blocks set ABORT_RC and jump here, outside any block.
:abort_exit
exit /b %ABORT_RC%

rem ============================================================
rem  README - notes for future you
rem ============================================================
rem
rem  Excluding a package is done with package manager pins, not regex. Adobe
rem  Acrobat IS pinned by default (a deliberate choice - see the [pins] section
rem  for why that is a security trade-off). Manage pins from the Pins tab or:
rem    winget pin list
rem    winget pin add --id Adobe.Acrobat.Reader.64-bit
rem    winget pin remove --id Adobe.Acrobat.Reader.64-bit
rem    choco pin list
rem    choco pin add -n=adobereader
rem
rem  Edit which steps run:
rem    notepad %LOCALAPPDATA%\SystemUpdate\topgrade.toml
rem
rem  Useful one-off flags:
rem    topgrade --dry-run             show plan, do nothing
rem    topgrade --only winget         run a single step
rem    topgrade --disable windows_update
rem    topgrade -y -k                 yes-to-all, keep window open
rem
rem  Remote home lab updates - add to topgrade.toml:
rem    [misc]
rem    remote_topgrades = ["user@host1.lan","user@host2.lan"]
rem    (requires topgrade installed on each remote)
rem
rem  EA app guard:
rem    The EA app updater occasionally uninstalls the client. This script
rem    blocks EA upgrades in both package managers and leaves repairs manual.
rem    EAappInstaller has been observed initiating unsolicited restarts.
rem
rem  Microsoft Store apps:
rem    Triggered via the MDM UpdateScanMethod (reliable) plus a best-effort
rem    "winget upgrade --source msstore". Store apps finish updating in the
rem    background, so they may not all be done by the time this window closes.
rem    Force a check anytime: open Store > Library > Get updates.
rem
rem ============================================================

rem -- :start_skills, :start_winupdate - steps that run in the background -----
rem    Each records its PID and exit code; the engine joins it before the summary.
:start_skills
if "%DASHBOARD_SKIP_APPS%"=="1" exit /b 0
if "%DASHBOARD_SKIP_OTHER_APPS%"=="1" exit /b 0
set "SKILLS_STATUS=running"
echo [skills] Updating agent skills...
start "" /b powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0steps\Invoke-BackgroundStep.ps1" -Script Update-AgentSkills.ps1 -PidFile "%SKILLS_PIDFILE%" -ResultFile "%SKILLS_RESULT%" -LogFile "%LOGFILE%"
exit /b 0

rem    steps\Invoke-WindowsUpdate.ps1 streams PSWindowsUpdate's progress as it
rem    happens and stops after 40 minutes. -ExecutionPolicy Bypass is REQUIRED:
rem    with no policy set (Restricted) its job cannot Import-Module
rem    PSWindowsUpdate.
:start_winupdate
if "%DASHBOARD_SKIP_WINUPDATE%"=="1" exit /b 0
set "WU_STATUS=running"
echo [winupdate] Installing Windows updates (this can take a while)...
start "" /b powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0steps\Invoke-BackgroundStep.ps1" -Script Invoke-WindowsUpdate.ps1 -PidFile "%WU_PIDFILE%" -ResultFile "%WU_RESULT%" -LogFile "%LOGFILE%"
exit /b 0

rem -- :relay - run this engine in the desktop session (started over SSH) ----
rem    Plain cmd.exe and schtasks, no Windows PowerShell: an SSH session
rem    reconnects the user's mapped network drives, and Windows PowerShell
rem    checks every drive when it starts. With a network drive's server down, the
rem    PowerShell that used to start the relay waited 9 minutes before doing
rem    anything (the test laptop, 2026-11-07). The task runs elevated in the signed-in
rem    desktop session (/it), which does not see those drives, and runs
rem    steps\Invoke-InDesktop.ps1. That writes the engine's output as numbered
rem    chunk files, printed here in order, then done.txt with the exit code.
:relay
set "RELAY_TAG=%RANDOM%%RANDOM%"
set "RELAY_DIR=%TEMP%\Upkeep_desktop_!RELAY_TAG!"
set "RELAY_TASK=Upkeep_Desktop_!RELAY_TAG!"
set "RELAY_RC=1"
mkdir "!RELAY_DIR!" 2>nul
(set DASHBOARD_ & set UPKEEP_) > "!RELAY_DIR!\env.txt" 2>nul
set "RELAY_RL=highest"
if "%USER_MODE%"=="1" set "RELAY_RL=limited"
schtasks /create /tn "!RELAY_TASK!" /tr "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File \"%~dp0steps\Invoke-InDesktop.ps1\" -WorkDir \"!RELAY_DIR!\"" /sc once /st 00:00 /it /rl !RELAY_RL! /f >nul 2>&1
if errorlevel 1 (
    echo [remote] Started over SSH, and the update could not be handed to your desktop session: creating the scheduled task failed.
    goto relay_cleanup
)
schtasks /run /tn "!RELAY_TASK!" >nul 2>&1
echo [remote] Started over SSH: running the update in your desktop session, where winget works. Output follows.
set /a RELAY_N=1, RELAY_WAIT=0
:relay_loop
if exist "!RELAY_DIR!\chunk_!RELAY_N!.txt" (
    type "!RELAY_DIR!\chunk_!RELAY_N!.txt"
    set /a RELAY_N+=1
    goto relay_loop
)
if exist "!RELAY_DIR!\done.txt" goto relay_done
if not exist "!RELAY_DIR!\started.txt" (
    set /a RELAY_WAIT+=1
    if !RELAY_WAIT! GEQ 90 (
        echo [remote] The update did not start in a desktop session within 90 seconds. Sign in to Windows with this account, at the PC or over Remote Desktop, and run it again: winget and normal-user updates only work in a desktop session.
        goto relay_cleanup
    )
)
ping -n 2 127.0.0.1 >nul
goto relay_loop
:relay_done
if exist "!RELAY_DIR!\chunk_!RELAY_N!.txt" (
    type "!RELAY_DIR!\chunk_!RELAY_N!.txt"
    set /a RELAY_N+=1
    goto relay_done
)
set /p RELAY_RC=<"!RELAY_DIR!\done.txt"
:relay_cleanup
schtasks /delete /tn "!RELAY_TASK!" /f >nul 2>&1
rd /s /q "!RELAY_DIR!" 2>nul
exit /b