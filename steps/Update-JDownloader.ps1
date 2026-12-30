# Update-JDownloader.ps1
# Runs a bounded JDownloader 2 self-update pass without opening the full GUI.
# Mechanism (verified against the JDownloader source mirror):
#   - Launch the bundled JRE with "-jar JDownloader.jar -update -norestart" and
#     JVM headless mode. The update check/apply happens in the first seconds of
#     startup; there is NO update-then-exit signal, so we bound the run ourselves.
#   - It checks for updates before it starts the program itself, and says on
#     its error output when that is done: "Launchstate: LAUNCHING_JD", then
#     "Initialisation finished" (5 s in, 2026-12-25; the next check is an hour
#     later). SettleSec seconds after that the pass ends: 9 of 13 December runs
#     sat out the whole bound. Without those lines the bound applies. Its log
#     files have the same lines, but only about a minute later.
#   - If JDownloader is already running, a new launch just forwards its args over
#     IPC to the existing instance and exits (no update, ambiguous exit code) -
#     in that case we skip; an open JD self-updates on its own 10-minute cycle.
#   - Success detection: build.json content diff + new files in logs\updatehistory\.
# Output lines are prefixed [jdownloader]. Exit 0 = ok/no-op, 1 = tool missing.

[CmdletBinding()]
param(
    # Empty = autodiscover across the known install locations (the official
    # installer commonly installs per-user to %LOCALAPPDATA%\JDownloader 2.0).
    [string]$JDownloaderPath = '',

    # The community-standard bound; real updates complete within seconds.
    [int]$TimeoutSec = 90,

    # Stop this long after JDownloader reports that its startup check is over.
    [int]$SettleSec = 10
)

$ErrorActionPreference = 'Continue'

if (-not $JDownloaderPath) {
    foreach ($candidate in @(
        'C:\Program Files\JDownloader'
        'C:\Program Files (x86)\JDownloader'
        (Join-Path $env:LOCALAPPDATA 'JDownloader 2.0')
        (Join-Path $env:USERPROFILE 'JDownloader 2.0')
    )) {
        if (Test-Path -LiteralPath (Join-Path $candidate 'JDownloader.jar')) {
            $JDownloaderPath = $candidate
            break
        }
    }
    if (-not $JDownloaderPath) {
        Write-Host '[jdownloader] Not found in any known location - skipping.'
        exit 0
    }
}

$java          = Join-Path $JDownloaderPath 'jre\bin\java.exe'
$jar           = Join-Path $JDownloaderPath 'JDownloader.jar'
$buildJson     = Join-Path $JDownloaderPath 'build.json'
$updateHistDir = Join-Path $JDownloaderPath 'logs\updatehistory'

if (-not (Test-Path -LiteralPath $jar)) {
    Write-Host "[jdownloader] Not installed at $JDownloaderPath - skipping."
    exit 0
}
if (-not (Test-Path -LiteralPath $java)) {
    # Fall back to PATH java if the bundled JRE layout ever changes
    $javaCmd = Get-Command java.exe -ErrorAction SilentlyContinue
    if ($javaCmd) { $java = $javaCmd.Source } else {
        # Exit 2 = "nothing to do here" (see Update-SteamGames.ps1). The
        # sibling skip paths above already exit 0; this one exiting 1 turned
        # the whole Apps category red on a machine with no Java.
        Write-Host '[jdownloader] No Java runtime found (bundled or PATH) - skipping.'
        exit 2
    }
}

if (Get-Process -Name 'JDownloader2' -ErrorAction SilentlyContinue) {
    Write-Host '[jdownloader] Already running - skipping (it self-updates while open).'
    exit 0
}

# One-time idempotent settings tweak: make the updater GUI auto-close when
# there is nothing to show, so unattended passes never leave a window behind.
$updSettings = Join-Path $JDownloaderPath 'cfg\org.jdownloader.updatev2.UpdateSettings.json'
if (Test-Path -LiteralPath $updSettings) {
    try {
        $s = Get-Content -LiteralPath $updSettings -Raw | ConvertFrom-Json
        $changed = $false
        foreach ($k in 'autohideguiiftherearenoupdatesenabled', 'autohideguiifsilentupdateswereinstalledenabled') {
            if (-not $s.$k) {
                # Assigning a property that doesn't exist on a
                # ConvertFrom-Json object THROWS on PS 5.1, and the catch
                # below would swallow it - silently abandoning both settings
                # on a fresh install whose json lacks these keys.
                if ($s.PSObject.Properties.Name -contains $k) {
                    $s.$k = $true
                } else {
                    $s | Add-Member -NotePropertyName $k -NotePropertyValue $true -Force
                }
                $changed = $true
            }
        }
        # WriteAllText, not Set-Content -Encoding UTF8: the latter emits a
        # UTF-8 BOM on PS 5.1, and a leading U+FEFF makes a strict JSON
        # parser reject the whole file.
        if ($changed) {
            [IO.File]::WriteAllText($updSettings, ($s | ConvertTo-Json -Depth 10))
        }
    } catch { Write-Host "[jdownloader] UpdateSettings patch failed: $($_.Exception.Message)" }
}

$beforeBuild = if (Test-Path -LiteralPath $buildJson) { Get-Content -LiteralPath $buildJson -Raw } else { '' }
$beforeHist  = if (Test-Path -LiteralPath $updateHistDir) { (Get-ChildItem -LiteralPath $updateHistDir -File).Count } else { 0 }

Write-Host "[jdownloader] Running bounded self-update pass (max ${TimeoutSec}s)..."
$launched = Get-Date
$said = Join-Path $env:TEMP ('Upkeep_jd_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$proc = Start-Process -FilePath $java `
    -ArgumentList '-Djava.awt.headless=true', '-jar', "`"$jar`"", '-update', '-norestart' `
    -WorkingDirectory $JDownloaderPath -WindowStyle Hidden -PassThru `
    -RedirectStandardOutput "$said.out" -RedirectStandardError "$said.err"
# Read the handle now: without it .NET reports no ExitCode later.
$null = $proc.Handle

function Get-HistoryCount {
    if (Test-Path -LiteralPath $updateHistDir) { @(Get-ChildItem -LiteralPath $updateHistDir -File).Count } else { 0 }
}
$deadline = $launched.AddSeconds($TimeoutSec)
$quietSince = $null
$history = -1
$checked = $false
while (-not $proc.WaitForExit(1000) -and (Get-Date) -lt $deadline) {
    if (-not $quietSince) {
        if ("$(Get-Content -LiteralPath "$said.err" -Raw -ErrorAction SilentlyContinue)" -match 'Launchstate: LAUNCHING_JD[\s\S]*Initialisation finished') { $quietSince = Get-Date }
        continue
    }
    # An update being applied writes a new file here: start counting again.
    $now = Get-HistoryCount
    if ($history -ge 0 -and $now -ne $history) { $quietSince = Get-Date }
    $history = $now
    if (((Get-Date) - $quietSince).TotalSeconds -ge $SettleSec) { $checked = $true; break }
}
# It may also end by itself, which is only a finished check when it says so.
if ($proc.HasExited -and $proc.ExitCode -eq 0) { $checked = $true }
if (-not $proc.HasExited) {
    # The updater may have self-restarted into a NEW pid; stop the original,
    # then any java/javaw process rooted in the JDownloader folder.
    Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
    Get-Process java, javaw -ErrorAction SilentlyContinue |
        Where-Object { $_.Path -like "$JDownloaderPath*" } |
        Stop-Process -Force -ErrorAction SilentlyContinue
    if ($checked) { Write-Host '[jdownloader] Update check finished - JDownloader closed again.' }
    else { Write-Host "[jdownloader] Bounded window elapsed - updater terminated." }
}

Start-Sleep -Seconds 1
Remove-Item -LiteralPath "$said.out", "$said.err" -Force -ErrorAction SilentlyContinue
$afterBuild = if (Test-Path -LiteralPath $buildJson) { Get-Content -LiteralPath $buildJson -Raw } else { '' }
$afterHist  = if (Test-Path -LiteralPath $updateHistDir) { (Get-ChildItem -LiteralPath $updateHistDir -File).Count } else { 0 }

if ($afterBuild -ne $beforeBuild -or $afterHist -gt $beforeHist) {
    Write-Host '[jdownloader] Update applied (build.json changed / new updatehistory log).'
} elseif ($checked) {
    Write-Host '[jdownloader] No update applied (already current).'
} else {
    # Not an error: JDownloader also updates itself while it is open.
    Write-Host '[jdownloader] Could not tell whether there is an update: its check did not finish. It looks again when you open it.'
    exit 2
}
exit 0
