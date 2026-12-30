<#
.SYNOPSIS
    Runs the winget upgrade pass and reports, per package, what it could NOT
    upgrade and why.

.DESCRIPTION
    `winget upgrade --all` prints a wall of text and returns a single exit
    code, so a package that quietly refuses to upgrade is invisible: the old
    inline version of this step piped everything through Tee-Object and always
    reported "ok". Packages could sit un-upgraded run after run with nothing
    in the summary to say so.

    This takes a before/after snapshot around the upgrade and reports the
    difference, naming every package that is still pending and the reason
    winget gave.

    The common reason is UPDATE_NOT_APPLICABLE (0x8A15002B): "A newer package
    version is available in a configured source, but it does not apply to your
    system or requirements." That means the manifest's installer doesn't match
    how the app is installed here - usually a user-scope install (HKCU) versus
    a machine-scope manifest, or an app that self-updates so winget's tracked
    version never moves. It is NOT a broken winget.

    Three refusals are recovered automatically before giving up on a package:

      * USER SCOPE vs ADMIN (0x8A15007D / -1978335107): "The package installed
        for user scope cannot be uninstalled when running with administrator
        privileges." The engine runs elevated so it can install machine-scope
        packages, which is exactly what makes winget refuse the user-scope
        ones. Retried unelevated via steps\Deelevate.ps1. Verified against
        Ventoy 1.1.16 -> 1.1.17, which fails elevated and succeeds unelevated.

      * MODIFIED PORTABLE (-1978335145): "Unable to remove Portable package as
        it has been modified; to override this check use --force." Portable
        packages are a bare exe plus a shim, and anything that rewrites either
        (topgrade updating itself, an antivirus rewriting the file) trips the
        hash check forever after. Retried with --force. Verified against
        topgrade 17.7.0 -> 17.9.0.

      * SCOPE MISMATCH: the manifest ships only a machine-scope installer but
        the app is installed user-scope (or vice versa). winget reports this as
        the generic UPDATE_NOT_APPLICABLE, so this step checks the ARP hive the
        app is registered in and says which way round it is, because the fix
        differs (reinstall at the other scope vs let the app self-update).
        Zed is the live example: installed under HKCU in %LOCALAPPDATA%, while
        ZedIndustries.Zed's manifest declares Scope: machine.

    When a package winget can't move is also available in Chocolatey, this
    retries it there (-NoChocoFallback to disable). That genuinely recovers
    some of them: the choco package sometimes ships an installer that applies
    where winget's does not.

.PARAMETER LogFile
    Append winget's raw output here (the engine passes its run log).

.PARAMETER NoChocoFallback
    Don't retry still-pending packages through Chocolatey.

.PARAMETER NoDeelevatedRetry
    Don't retry user-scope packages unelevated. Escape hatch for environments
    where registering a scheduled task is blocked by policy.

    Packages winget structurally cannot move here (scope mismatch, a changed
    install technology, apps that update themselves) are not failures: they
    are written to Reports\manual-updates-winget.json and listed at the end of
    the run by steps\Show-ManualUpdates.ps1, and the step exits 3.

.NOTES
    Exit codes: 0 = pending packages were updated; 2 = winget is absent;
    3 = everything that could be updated was, the rest needs a manual update;
    4 = the same, and the rest is installed when Windows next starts;
    1 = inventory/upgrade failed or packages remain pending after retries.
#>
[CmdletBinding()]
param(
    [string]$LogFile,
    [switch]$NoChocoFallback,
    [switch]$NoDeelevatedRetry,
    [switch]$RetryFailed,
    [switch]$InventoryOnly,
    # topgrade config: when given, topgrade's quick steps run alongside winget.
    [string]$TopgradeConfig,
    # Where to write the ids winget lists as needing explicit targeting.
    [string]$ExplicitListPath
)

$ErrorActionPreference = 'Continue'
if ($env:DASHBOARD_SKIP_OTHER_APPS -eq '1') { $NoChocoFallback = $true }
# Portable user mode: never ask for administrator rights.
# Only packages installed for this Windows account are listed and updated;
# machine-wide ones are named once and left for the installed Upkeep.
# Set by Upkeep-NoAdmin.exe.
$userMode = $env:UPKEEP_USER_MODE -eq '1'
if ($userMode) { $NoChocoFallback = $true }
$ignorePath = Join-Path $env:LOCALAPPDATA 'Upkeep\winget-ignore.json'
$ignoredIds = @()
if (Test-Path -LiteralPath $ignorePath) { $ignoredIds = @((Get-Content -LiteralPath $ignorePath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop)) }
# A Claude Code / Codex CLI install the AI CLI step is about to replace with
# another method (settings.json AiCliChannels) is not upgraded here first.
$aiCliWinget = @{ 'claude-code' = 'Anthropic.ClaudeCode'; 'codex' = 'OpenAI.Codex' }
$settingsPath = Join-Path (Split-Path $PSScriptRoot -Parent) 'settings.json'
if (Test-Path -LiteralPath $settingsPath) {
    try {
        $channels = (Get-Content -LiteralPath $settingsPath -Raw | ConvertFrom-Json).AiCliChannels
        if ($channels) {
            foreach ($p in $channels.PSObject.Properties) {
                $want = "$($p.Value)".Trim().ToLower()
                if ($aiCliWinget.ContainsKey($p.Name) -and $want -in @('npm', 'native')) { $ignoredIds += $aiCliWinget[$p.Name] }
            }
        }
    } catch {}
}
$selectedIds = @()
$selectionMode =-not [string]::IsNullOrWhiteSpace($env:UPKEEP_SELECTED_IDS)
if ($selectionMode) {
    $selectedIds = @(($env:UPKEEP_SELECTED_IDS | ConvertFrom-Json -ErrorAction Stop))
    foreach ($id in $selectedIds) { if ($id -notmatch '^[A-Za-z0-9][A-Za-z0-9._+\-]+$') { throw 'Invalid selected package ID.' } }
}

. (Join-Path $PSScriptRoot 'Deelevate.ps1')
. (Join-Path $PSScriptRoot 'InUse.ps1')
. (Join-Path $PSScriptRoot 'Pending.ps1')

# winget lives in the per-user WindowsApps folder, which can be missing from
# the saved user PATH (seen 2026-11-28) while winget itself is fine.
if (-not (Get-Command winget -ErrorAction SilentlyContinue)) {
    $windowsApps = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps'
    if (Test-Path -LiteralPath (Join-Path $windowsApps 'winget.exe')) { $env:Path += ";$windowsApps" }
}
if (-not (Get-Command winget -ErrorAction SilentlyContinue)) {
    # Exit 2 = "nothing to do here", not a failure - the engine already
    # printed its own [warn] about winget being unavailable, and reporting
    # this as an error made the two lines contradict each other in one log.
    Write-Host '[winget] winget is not available - skipping.'
    exit 2
}

# Parses `winget upgrade` table output into id -> available-version.
# winget has no --output json for upgrade, so this uses the header column
# offsets rather than splitting on whitespace (names contain spaces).
function Get-PendingUpgrades {
    param([string]$Scope = $(if ($userMode) { 'user' } else { '' }))
    $scopeArgs = if ($Scope) { @('--scope', $Scope) } else { @() }
    $raw = winget upgrade --include-unknown --accept-source-agreements --disable-interactivity @scopeArgs 2>&1 | Out-String
    if ($LASTEXITCODE -notin @(0, -1978335212, -1978335189)) {
        throw "winget inventory failed (exit $LASTEXITCODE): $raw"
    }
    $lines = $raw -split "`r?`n"
    $result = @{}

    # winget prints a SECOND table with the same header for packages that
    # "require explicit targeting" (Anaconda et al). Stop looking before it:
    # when nothing ordinary is pending there is no first table at all, and a
    # naive first-match would latch onto the explicit-targeting header and
    # report those as normal pending upgrades. The engine already handles
    # that set separately at the end of the run.
    $limit = $lines.Count
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match 'require explicit targeting') { $limit = $i; break }
    }
    # The explicit-targeting table, saved once for the end-of-run offer, so
    # the engine no longer runs a second full scan to find it.
    if ($ExplicitListPath -and -not $script:explicitWritten -and -not $InventoryOnly -and -not $selectionMode -and $env:DASHBOARD_SKIP_OTHER_APPS -ne '1') {
        $script:explicitWritten = $true
        $explicit = @()
        if ($limit -lt $lines.Count -and ($limit + 2) -lt $lines.Count -and $lines[$limit + 2].Trim() -match '^-{5,}$') {
            $cols = @([regex]::Matches($lines[$limit + 1], '\S.*?(?=\s{2,}|$)'))
            if ($cols.Count -lt 3) { $cols = @([regex]::Matches($lines[$limit + 1], '\S+')) }
            if ($cols.Count -ge 3) {
                for ($k = $limit + 3; $k -lt $lines.Count; $k++) {
                    $l = $lines[$k]
                    if ([string]::IsNullOrWhiteSpace($l) -or $l -match '^\d+ package') { break }
                    if ($l.Length -le $cols[2].Index) { continue }
                    $xid = $l.Substring($cols[1].Index, $cols[2].Index - $cols[1].Index).Trim()
                    if ($xid -match '^[A-Za-z0-9][A-Za-z0-9._+\-]+$') { $explicit += $xid }
                }
            }
        }
        Remove-Item -LiteralPath $ExplicitListPath -ErrorAction SilentlyContinue
        if ($explicit.Count) { $explicit | Set-Content -LiteralPath $ExplicitListPath -Encoding ASCII }
    }

    $headerIdx = -1
    for ($i = 0; $i -lt ($limit - 1); $i++) {
        if ($lines[$i + 1].Trim() -match '^-{5,}$') { $headerIdx = $i; break }
    }
    if ($headerIdx -lt 0) { return $result }
    # Column positions are stable across translated header labels.
    # winget pads a column with a single space when its widest value is exactly
    # as long as the label ("Version Available Source" over "Unknown 6.0.0"),
    # which merges labels when splitting on two spaces. The labels are one
    # word each, so the five words are the columns. Splitting on two spaces
    # first merged "Available Source" over "2.0.7.890" into one column, every
    # row's version read "1.0.111   winget", and the run updated nothing
    # with 9 packages pending (2026-11-13).
    $columns = @([regex]::Matches($lines[$headerIdx], '\S+'))
    if ($columns.Count -ne 5) { $columns = @([regex]::Matches($lines[$headerIdx], '\S.*?(?=\s{2,}|$)')) }
    if ($columns.Count -lt 4) { $columns = @([regex]::Matches($lines[$headerIdx], '\S+')) }
    if ($columns.Count -lt 4) { throw 'Unrecognized winget inventory columns; refusing to report a successful inventory.' }
    $idPos = $columns[1].Index
    $verPos = $columns[2].Index
    $availPos = $columns[3].Index
    $srcPos = if ($columns.Count -gt 4) { $columns[4].Index } else { -1 }

    $rows = 0
    for ($j = $headerIdx + 2; $j -lt $limit; $j++) {
        $l = $lines[$j]
        if ([string]::IsNullOrWhiteSpace($l)) { break }
        if ($l -match '^\d+ upgrades? available') { break }
        # The pins footer ("N package(s) have pins that prevent upgrade...")
        # is long enough to survive the length check below and would be
        # sliced into a garbage package id.
        if ($l -match 'pins that prevent upgrade') { break }
        if ($l -match '^\d+ package\(s\) (have|are)') { break }
        if ($l.Length -le $availPos) { continue }

        $id = $l.Substring($idPos, $verPos - $idPos).Trim()
        $cur = $l.Substring($verPos, $availPos - $verPos).Trim()
        $end = if ($srcPos -gt $availPos -and $l.Length -gt $srcPos) { $srcPos - $availPos } else { $l.Length - $availPos }
        $avail = $l.Substring($availPos, $end).Trim()
        if ($avail -match '\s') { $rows++ }
        if ($id -match '^[A-Za-z0-9][A-Za-z0-9._+\-]+$' -and $avail -notmatch '\s') { $result[$id] = [pscustomobject]@{ Id = $id; Name = $l.Substring(0, $idPos).Trim(); Current = $cur; Available = $avail } }
    }
    # A version with a space in it means the columns were misread; with no
    # row read, that is not "nothing pending".
    if ($rows -gt 0 -and $result.Count -eq 0) { throw "Could not read winget's upgrade table ($rows row(s) misread); refusing to report nothing pending.`n$raw" }
    # Never individually retry the installer that caused an unsolicited reboot.
    $result.Remove('ElectronicArts.EADesktop')
    # Launchers that update themselves when they start, which Upkeep does
    # after the updates (steps\Start-Launchers.ps1). winget cannot upgrade
    # Battle.net at all: its manifest requires --location, so it failed with
    # -1978335137 "Install location is required" on the test laptop (2026-11-03), and
    # its version reads Unknown, so it came back on every run.
    foreach ($key in @($script:launcherUpdatesItself.Keys)) {
        if (-not $result.ContainsKey($key)) { continue }
        $result.Remove($key)
        if (-not $InventoryOnly -and -not $script:launcherNoted.ContainsKey($key)) {
            $script:launcherNoted[$key] = $true
            Write-Host "[winget] $key : skipped - $($script:launcherUpdatesItself[$key])"
        }
    }
    # Epic's new launcher (0.x, installed per account, updates itself) and the
    # legacy one (1.3.x) share a name, so winget offers the legacy one as an
    # update. Its own description calls that a false positive (2026-12).
    $epic = $result['EpicGames.EpicGamesLauncher']
    if ($epic -and $epic.Current -match '^0\.') {
        $result.Remove($epic.Id)
        if (-not $InventoryOnly -and -not $script:launcherNoted.ContainsKey($epic.Id)) {
            $script:launcherNoted[$epic.Id] = $true
            Write-Host "[winget] $($epic.Id) : skipped - Epic's new launcher ($($epic.Current)) updates itself; winget only has the older one ($($epic.Available))."
        }
    }
    foreach ($key in @($result.Keys)) {
        if ($ignoredIds -contains $key -or ($selectionMode -and $selectedIds -notcontains $key)) { $result.Remove($key); continue }
        $installed = Get-NameVersion -Name $result[$key].Name
        $offered = ConvertTo-LooseVersion $result[$key].Available
        if ($result[$key].Current -eq 'Unknown' -and $installed -and $offered -and $installed -ge $offered) {
            if (-not $script:versionGuarded.ContainsKey($key)) {
                $script:versionGuarded[$key] = "$installed"
                if (-not $InventoryOnly) {
                    Write-Host "[winget] $key : skipped - winget cannot read its version, but '$($result[$key].Name)' is already at or above $($result[$key].Available). Upgrading would reinstall or downgrade it."
                }
            }
            $result.Remove($key)
        }
    }
    $result
}

# First 2-4 dotted numeric parts as a [version], or $null ("156.0-1" -> 156.0).
function ConvertTo-LooseVersion {
    param([string]$Text)
    $m = [regex]::Match("$Text", '\d+(\.\d+){1,3}')
    if (-not $m.Success) { return $null }
    try { [version]$m.Value } catch { $null }
}

# Some installers never write DisplayVersion, so winget lists the package as
# "Unknown" and --include-unknown reinstalls whatever the manifest offers on
# every run - even an OLDER build (DiskGenius V6.2.0 was replaced by 6.0.0).
# Their display name often carries the real version; use it as a guard.
function Get-NameVersion {
    param([string]$Name)
    $m = [regex]::Match("$Name", '(?i)(?:^|\s)v?(\d+(\.\d+){1,3})\b')
    if (-not $m.Success) { return $null }
    ConvertTo-LooseVersion $m.Groups[1].Value
}
# winget does not take two listings at once well, and UpkeepMonitor.exe also
# lists (steps\Check-Updates.ps1). Whoever comes second waits; after 90 seconds
# it goes ahead anyway.
function Invoke-OneListing {
    param([scriptblock]$Script)
    $mutex = $null; $held = $false
    $until = (Get-Date).AddSeconds(90)
    while (-not $held -and (Get-Date) -lt $until) {
        try {
            if (-not $mutex) { $mutex = New-Object System.Threading.Mutex($false, 'Local\Upkeep.WingetListing') }
            $held = $mutex.WaitOne(1000)
        } catch [System.Threading.AbandonedMutexException] { $held = $true }
        catch {
            # Made by an elevated Upkeep: it can't be opened from here until
            # that one is done with it.
            if ($_.Exception.GetBaseException() -is [System.Threading.AbandonedMutexException]) { $held = $true }
            else { Start-Sleep -Milliseconds 500 }
        }
    }
    try { & $Script }
    finally {
        if ($held) { $mutex.ReleaseMutex() }
        if ($mutex) { $mutex.Dispose() }
    }
}
$script:versionGuarded = @{}
$script:launcherUpdatesItself = @{
    'Blizzard.BattleNet' = 'Battle.net updates itself when it starts, and Upkeep starts it after the updates.'
    # winget's installer only starts G HUB's own updater and returns; the
    # client lane runs that updater instead (steps\Update-GHub.ps1).
    'Logitech.GHUB' = 'G HUB updates through its own updater, which Upkeep runs in this update (G HUB row).'
}
$script:launcherNoted = @{}

# Installers that refuse to run while their app is open. The engine starts
# Epic before this step (steps\Start-Launchers.ps1), so Epic's MSI always hit
# its LaunchCondition "Epic Games Launcher is currently running" and failed
# with 1603. Close the app, upgrade, then start it again the same way.
$script:closeBeforeUpgrade = @{
    'EpicGames.EpicGamesLauncher' = @{ Processes = @('EpicGamesLauncher', 'EpicWebHelper'); Main = 'EpicGamesLauncher'; Arguments = '-silent' }
}

# Apps that ship their own updater and that winget cannot move (Edge's
# manifest switched install technology, 0x8A15008E). Never suggest a winget
# uninstall for these; let the app's updater do it.
$script:selfUpdating = @{
    'Microsoft.Edge' = 'Edge updates itself. Open edge://settings/help to finish the update.'
}
$script:selfUpdateAttempt = @{}

# Installers that abort when their program is in use and that must not be
# closed for the user. Git for Windows cancels its own setup ("The following
# process(es) use Git for Windows ... Defaulting to Cancel", exit 1) while any
# bash.exe, ssh.exe or sleep.exe from its folder runs - and terminals and
# Claude Code sessions keep those alive. It failed winget on 2026-10-24, -26
# and -28. Not started while in use; listed for a manual update instead.
$script:blockedWhileInUse = @{
    'Git.Git' = @{ Name = 'Git for Windows'; Folder = { Get-GitInstallDir } }
}

# Names what holds $Id's program open, or $null when nothing does.
function Get-InUseBlocker {
    param([string]$Id)
    $spec = $script:blockedWhileInUse[$Id]
    if (-not $spec) { return $null }
    $users = @(Get-FolderProcesses -Folder (& $spec.Folder))
    if (-not $users.Count) { return $null }
    [pscustomobject]@{ Name = $spec.Name; Folder = (& $spec.Folder); List = (Format-ProcessCounts $users) }
}

# See the note after the upgrade pass.
$script:wingetItself = 'Microsoft.AppInstaller'
$wingetReplaced = $false

if ($InventoryOnly) {
    [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false)
    try { ConvertTo-Json -InputObject @((Invoke-OneListing { Get-PendingUpgrades }).Values | Sort-Object Name) -Compress }
    catch { Write-Output $_.Exception.Message; exit 1 }
    exit 0
}

# Which ARP hive is this app registered in? HKCU means a user-scope install,
# and a manifest that only ships a machine-scope installer will never apply to
# it. Matched on the winget id's product half because ARP DisplayNames rarely
# match the id ("ZedIndustries.Zed" -> "Zed").
# winget unpacks portable packages into one folder per package id.
function Test-WingetPortable {
    param([string]$Id)
    $root = Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Packages'
    [bool](Get-ChildItem -LiteralPath $root -Directory -Filter "$($Id)_*" -ErrorAction SilentlyContinue | Select-Object -First 1)
}

function Get-InstallScope {
    param([string]$Id)

    $product = ($Id -split '\.')[-1]
    if (-not $product) { return 'unknown' }
    $pattern = [regex]::Escape($product)

    $hives = @(
        @{ Scope = 'user'; Path = 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*' },
        @{ Scope = 'machine'; Path = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*' },
        @{ Scope = 'machine'; Path = 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*' }
    )
    foreach ($h in $hives) {
        $hit = Get-ItemProperty $h.Path -ErrorAction SilentlyContinue |
            Where-Object { $_.DisplayName -match $pattern } |
            Select-Object -First 1
        if ($hit) { return $h.Scope }
    }
    'unknown'
}

# Closes an app listed in $closeBeforeUpgrade. Returns how to start it again,
# or $null when it was not running.
function Stop-AppForUpgrade {
    param([string]$Id)
    $spec = $script:closeBeforeUpgrade[$Id]
    if (-not $spec) { return $null }
    $running = @(Get-Process -Name $spec.Processes -ErrorAction SilentlyContinue)
    if (-not $running.Count) { return $null }
    $main = $running | Where-Object { $_.ProcessName -eq $spec.Main } | Select-Object -First 1
    $path = if ($main) { $main.Path } else { $null }
    Write-Host "[winget]   $Id : closing $($spec.Main) so its installer can run..."
    $running | Stop-Process -Force -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 3
    [pscustomobject]@{ Path = $path; Arguments = $spec.Arguments }
}

# Runs the app's own updater instead of winget. Once per run per app.
function Invoke-SelfUpdate {
    param([string]$Id)
    if ($script:selfUpdateAttempt.ContainsKey($Id)) { return $script:selfUpdateAttempt[$Id] }
    $result = [pscustomobject]@{ ExitCode = 1; Output = $script:selfUpdating[$Id] }
    if ($Id -eq 'Microsoft.Edge' -and (Test-Elevated)) {
        # An on-demand install of the stable channel over an existing Edge is
        # how EdgeUpdate itself updates it; profile and settings are kept.
        # Needed because some debloat tools delete the MicrosoftEdgeUpdate*
        # scheduled tasks, after which Edge never updates on its own.
        $exe = Join-Path ${env:ProgramFiles(x86)} 'Microsoft\EdgeUpdate\MicrosoftEdgeUpdate.exe'
        if (Test-Path -LiteralPath $exe) {
            Write-Host "[winget]   $Id : asking Edge's own updater to install the new version..."
            $p = Start-Process -FilePath $exe -ArgumentList '/silent', '/install', '"appguid={56EB18F8-B008-4CBD-B6D2-8C97FE7E9062}&appname=Microsoft%20Edge&needsadmin=True"' -Wait -PassThru
            $result = [pscustomobject]@{ ExitCode = $p.ExitCode; Output = "EdgeUpdate exit $($p.ExitCode)" }
        }
    }
    $script:selfUpdateAttempt[$Id] = $result
    $result
}

# A per-user Inno Setup install (HKCU ARP key ending in _is1) whose manifest
# only declares a machine-scope installer: winget refuses the upgrade, but the
# installer itself is per-user and upgrades in place with /CURRENTUSER. Zed is
# the live example. winget download still verifies the manifest hash, and the
# file must carry a valid Authenticode signature before it is run.
function Update-UserScopeInno {
    param([string]$Id)
    $product = ($Id -split '\.')[-1]
    if (-not $product) { return $false }
    $arp = Get-ChildItem 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall' -ErrorAction SilentlyContinue |
        Where-Object { $_.PSChildName -like '*_is1' -and "$((Get-ItemProperty -LiteralPath $_.PSPath).DisplayName)" -match [regex]::Escape($product) } |
        Select-Object -First 1
    if (-not $arp) { return $false }

    $dir = Join-Path $env:TEMP ('Upkeep_dl_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    try {
        Write-Host "[winget]   $Id : per-user Inno install - downloading the installer to update it per-user..."
        $out = winget download --id $Id --exact --download-directory $dir --accept-source-agreements `
            --accept-package-agreements --disable-interactivity 2>&1 | Out-String
        if ($LogFile) { try { $out | Out-File -FilePath $LogFile -Append -Encoding utf8 } catch {} }
        $exe = Get-ChildItem -LiteralPath $dir -Filter '*_inno_*.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $exe) { return $false }
        if ((Get-AuthenticodeSignature -LiteralPath $exe.FullName).Status -ne 'Valid') {
            Write-Host "[winget]   $Id : downloaded installer is not validly signed - not running it."
            return $false
        }
        $path = $exe.FullName.Replace("'", "''")
        $run = "`$p = Start-Process -FilePath '$path' -ArgumentList '/VERYSILENT','/SUPPRESSMSGBOXES','/NORESTART','/CURRENTUSER' -Wait -PassThru; `$global:LASTEXITCODE = `$p.ExitCode"
        if (Test-Elevated) {
            if ($NoDeelevatedRetry) { return $false }
            $r = Invoke-Deelevated -Command $run
            return ($null -ne $r -and $r.ExitCode -eq 0)
        }
        Invoke-Expression $run
        return ($LASTEXITCODE -eq 0)
    } finally {
        Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# One `winget upgrade` attempt. Returns exit code + combined output.
$script:etcherWorkerAttempt = $null
function Invoke-WingetUpgrade {
    param([string]$Id, [string[]]$Extra = @())

    # Etcher's Squirrel bootstrapper can return success before its worker
    # fails under elevation, leaving a partial app folder and the old ARP
    # version. Run this per-user installer as the desktop user from the start.
    if ($Id -eq 'Balena.Etcher' -and (Test-Elevated) -and (Get-InstallScope -Id $Id) -eq 'user') {
        # A bootstrapper or timed-out worker may still be installing. Never
        # launch another worker for this package during the same run.
        if ($null -ne $script:etcherWorkerAttempt) { return $script:etcherWorkerAttempt }
        if ($NoDeelevatedRetry) {
            return [pscustomobject]@{ ExitCode = 1; Output = 'balenaEtcher requires a normal-user update; unelevated execution is disabled.' }
        }
        $worker = Invoke-Deelevated -Command 'winget upgrade --id Balena.Etcher --exact --include-unknown --silent --disable-interactivity --accept-source-agreements --accept-package-agreements'
        if ($null -eq $worker) {
            return [pscustomobject]@{ ExitCode = 1; Output = 'Could not start the normal-user balenaEtcher update.' }
        }
        $script:etcherWorkerAttempt = [pscustomobject]@{ ExitCode = $worker.ExitCode; Output = $worker.Output }
        return $script:etcherWorkerAttempt
    }
    if ($script:selfUpdating.ContainsKey($Id)) { return Invoke-SelfUpdate -Id $Id }
    $blocker = Get-InUseBlocker -Id $Id
    if ($blocker) {
        return [pscustomobject]@{ ExitCode = 1; InUse = $blocker
            Output = "[winget]   $Id : not started - $($blocker.Name) is in use by $($blocker.List)." }
    }
    $restart = Stop-AppForUpgrade -Id $Id
    try {
        $out = winget upgrade --id $Id --exact --include-unknown --silent --disable-interactivity `
            --accept-source-agreements --accept-package-agreements @Extra 2>&1 | Out-String
        $code = $LASTEXITCODE
    } finally {
        # As the normal user: games started from an elevated Epic launcher
        # would run as administrator too.
        $launchers = Join-Path $PSScriptRoot 'Start-Launchers.ps1'
        if ($restart -and $Id -eq 'EpicGames.EpicGamesLauncher' -and (Test-Path -LiteralPath $launchers)) {
            & $launchers -Only Epic -SettleSec 1
        } elseif ($restart -and $restart.Path -and (Test-Path -LiteralPath $restart.Path)) {
            Start-Process -FilePath $restart.Path -ArgumentList $restart.Arguments -ErrorAction SilentlyContinue
        }
    }
    [pscustomobject]@{ ExitCode = $code; Output = $out }
}

# --- Two install lanes ---------------------------------------------------------
# Installs used to run strictly one after another, which was 70-75% of a run
# (8 of 11 minutes on 2026-11-05). Windows Installer runs one MSI at a time,
# but EXE/Inno/Nullsoft/portable/MSIX installers don't use it. So packages
# whose installer is not MSI-based go to a second lane that runs alongside
# the first. A lane-two install that still hits "another installation is in
# progress" (an EXE that starts msiexec itself) is retried at the end.
# UPKEEP_WINGET_SERIAL=1 turns this off.
$script:laneTwoTypes = @('exe', 'inno', 'nullsoft', 'portable', 'msix', 'appx', 'msstore')

# A runspace inherits nothing; a test's fake winget function is carried over.
function Get-WingetPrelude {
    $cmd = Get-Command winget -CommandType Function -ErrorAction SilentlyContinue
    if ($cmd) { "function winget {`n$($cmd.Definition)`n}`n" } else { '' }
}

# Installer type per id, from `winget show`, several at a time. The label is
# translated, the value is not, so this matches the value.
function Get-InstallerTypes {
    param([string[]]$Ids)
    $types = @{}
    if (-not $Ids.Count) { return $types }
    $prelude = Get-WingetPrelude
    $pool = [runspacefactory]::CreateRunspacePool(1, 6)
    $pool.Open()
    $jobs = foreach ($id in $Ids) {
        $ps = [powershell]::Create()
        $ps.RunspacePool = $pool
        [void]$ps.AddScript("param(`$Id)`n" + $prelude + {
                $out = winget show --id $Id --exact --accept-source-agreements --disable-interactivity 2>&1 | Out-String
                $m = [regex]::Match($out, '(?im)^\s*[^:\r\n]+:\s*(msi|wix|burn|exe|inno|nullsoft|portable|msix|appx|zip|msstore)\s*$')
                if ($m.Success) { $m.Groups[1].Value.ToLower() } else { '' }
            }.ToString()).AddArgument($id)
        [pscustomobject]@{ Id = $id; PS = $ps; Handle = $ps.BeginInvoke() }
    }
    foreach ($j in $jobs) {
        try { $types[$j.Id] = "$(@($j.PS.EndInvoke($j.Handle))[-1])" } catch { $types[$j.Id] = '' }
        $j.PS.Dispose()
    }
    $pool.Close()
    $types
}

# Starts lane two: one runspace upgrading $Ids in order. Results are read
# with Receive-LaneTwo while lane one keeps going.
function Start-LaneTwo {
    param([string[]]$Ids, [string]$ReadyDir)
    $ps = [powershell]::Create()
    [void]$ps.AddScript("param(`$Ids, `$ReadyDir, `$StallSec)`n" + (Get-WingetPrelude) + $script:prefetchHelpers.ToString() + {
            $left = New-Object System.Collections.ArrayList(, [string[]]$Ids)
            while ($left.Count) {
                # Next package whose download finished (all of them when not downloading ahead).
                $id = $null; $note = ''; $deadline = (Get-Date).AddSeconds(900)
                while (-not $id) {
                    foreach ($c in @($left)) { if (-not $ReadyDir -or (Test-Path -LiteralPath (Join-Path $ReadyDir "$c.ready"))) { $id = $c; break } }
                    if (-not $id) {
                        foreach ($c in @($left)) {
                            if (Test-PrefetchStalled -Root $ReadyDir -Id $c -StallSec $StallSec) {
                                Stop-PrefetchDownload -Root $ReadyDir -Id $c
                                $id = $c; $note = (Get-PrefetchStallNote -Id $c -StallSec $StallSec) + "`n"; break
                            }
                        }
                    }
                    if (-not $id -and (Get-Date) -gt $deadline) { $id = $left[0] }
                    if (-not $id) { Start-Sleep -Milliseconds 500 }
                }
                [void]$left.Remove($id)
                $started = Get-Date
                $out = winget upgrade --id $id --exact --include-unknown --silent --disable-interactivity `
                    --accept-source-agreements --accept-package-agreements 2>&1 | Out-String
                [pscustomobject]@{ Id = $id; ExitCode = $LASTEXITCODE; Output = $note + $out; Seconds = ((Get-Date) - $started).TotalSeconds }
            }
        }.ToString()).AddArgument($Ids).AddArgument($ReadyDir).AddArgument($script:prefetchStallSec)
    $output = New-Object 'System.Management.Automation.PSDataCollection[psobject]'
    $inbox = New-Object 'System.Management.Automation.PSDataCollection[psobject]'
    $inbox.Complete()
    [pscustomobject]@{ PS = $ps; Output = $output; Handle = $ps.BeginInvoke($inbox, $output); Read = 0 }
}

# Starts the normal-user lane. winget refuses to update a portable app
# installed for one account from an elevated process (0x8A15007D), and Upkeep
# is elevated: in 44 of 50 logged attempts the first try was refused and the
# app was then updated without administrator rights, one by one, after
# everything else (14 to 70 s a run in December). Those apps go straight to
# the normal user, while the other lanes install.
function Start-UserLane {
    param([string[]]$Ids)
    $ps = [powershell]::Create()
    [void]$ps.AddScript({
            param($Ids, $Helper)
            . $Helper
            foreach ($id in $Ids) {
                $started = Get-Date
                $r = Invoke-Deelevated -Command "winget upgrade --id $id --exact --include-unknown --silent --disable-interactivity --accept-source-agreements --accept-package-agreements"
                [pscustomobject]@{ Id = $id; ExitCode = $r.ExitCode; Output = "$($r.Output)"; Status = "$($r.Status)"; Seconds = ((Get-Date) - $started).TotalSeconds }
            }
        }.ToString()).AddArgument($Ids).AddArgument((Join-Path $PSScriptRoot 'Deelevate.ps1'))
    $output = New-Object 'System.Management.Automation.PSDataCollection[psobject]'
    $inbox = New-Object 'System.Management.Automation.PSDataCollection[psobject]'
    $inbox.Complete()
    [pscustomobject]@{ PS = $ps; Output = $output; Handle = $ps.BeginInvoke($inbox, $output); Read = 0 }
}

function Receive-LaneTwo {
    param($Lane, [switch]$Wait)
    if ($Wait) { try { $Lane.PS.EndInvoke($Lane.Handle) | Out-Null } catch {} }
    $new = @()
    while ($Lane.Read -lt $Lane.Output.Count) { $new += $Lane.Output[$Lane.Read]; $Lane.Read++ }
    $new
}

function Test-InstallerBusy {
    param($Attempt)
    $Attempt.ExitCode -in @(1618, -1978335233) -or "$($Attempt.Output)" -match '(?i)another install(ation)? is (already )?in progress'
}

# --- Download ahead, install as downloads finish -------------------------------
# For the big packages the download is most of the time (CUDA 224 s, Ollama
# 106-126 s), and each one used to start only after the previous install had
# finished. winget reuses an installer it finds in its own cache: a file named
# after the installer's SHA-256 in %TEMP%\WinGet\<Id>.<Version>\ ("Existing
# installer file hash matches. Will use existing installer", verified with
# winget 1.29 on 2026-11-07). So every pending package is downloaded at once
# (four at a time) with `winget download`, placed there, and the lanes install
# each package as its download finishes. A failed or slow download only means
# winget downloads that package itself; a different installer than the one
# downloaded has a different hash and is downloaded as usual.
# UPKEEP_NO_PREFETCH=1 turns this off.
#
# A download can also never finish. Two downloads that need the same file
# (Microsoft.PowerShell, and GitHub.Copilot, which depends on it) collide:
# run side by side, one fails with 0x80070020 "being used by another
# process", and in a run one never returned. The installs waited 15 minutes
# for it and the end of the step waited forever (2026-11-12 and 11-13). So a
# download that has not grown for $prefetchStallSec, or is still running
# after $prefetchMaxSec, is stopped and winget downloads that package itself
# during the install; the step never waits on a download once the installs
# are done. A package's files growing (a dependency or the installer
# arriving) restarts the wait, so a multi-file download is not cut off
# at 5 minutes. Growth is the only signal: `winget download` shows no
# partial file while it fetches (a 350 MB installer appeared in one step,
# 2026-11-28), and the bytes are not counted against winget.exe either,
# so the wait cannot be shorter than the old fixed 5 minutes.
$script:prefetch = $null
$script:prefetchStallSec = 300
$script:prefetchMaxSec = 1800
if ("$env:UPKEEP_PREFETCH_STALL_SEC" -match '^\d+$') { $script:prefetchStallSec = [int]$env:UPKEEP_PREFETCH_STALL_SEC }
# Also defined inside lane two's runspace.
$script:prefetchHelpers = {
    # Bytes downloaded so far: `winget download` writes into its -d folder,
    # and winget stages installers under %TEMP%\WinGet\<Id>.<Version>.
    function Get-PrefetchBytes([string]$Root, [string]$Id) {
        $total = 0
        $dirs = @(Join-Path $Root $Id)
        $stage = Join-Path $env:TEMP 'WinGet'
        if (Test-Path -LiteralPath $stage) {
            $dirs += @(Get-ChildItem -LiteralPath $stage -Directory -ErrorAction SilentlyContinue |
                    Where-Object { $_.Name.StartsWith("$Id.", [StringComparison]::OrdinalIgnoreCase) } | ForEach-Object { $_.FullName })
        }
        foreach ($d in $dirs) {
            if (-not (Test-Path -LiteralPath $d)) { continue }
            # A directory listing shows a file that is still being written as
            # 0 bytes until it is closed (seen with winget's .tmp download
            # file), so each size is read from the file itself.
            foreach ($f in @(Get-ChildItem -LiteralPath $d -File -Recurse -ErrorAction SilentlyContinue)) {
                try { $total += ([System.IO.FileInfo]::new($f.FullName)).Length } catch {}
            }
        }
        [long]$total
    }
    function Test-PrefetchStalled([string]$Root, [string]$Id, [int]$StallSec, [int]$MaxSec = 1800) {
        if (-not $Root) { return $false }
        $mark = Join-Path $Root "$Id.started"
        if (-not (Test-Path -LiteralPath $mark)) { return $false }
        $now = Get-Date
        if (($now - (Get-Item -LiteralPath $mark).LastWriteTime).TotalSeconds -ge $MaxSec) { return $true }
        # Sizes are read at most every 5 s per package; the lanes poll faster.
        if (-not $script:prefetchSeen) { $script:prefetchSeen = @{} }
        $seen = $script:prefetchSeen[$Id]
        if ($seen -and ($now - $seen.Checked).TotalSeconds -lt 5) { return ($now - $seen.Grew).TotalSeconds -ge $StallSec }
        $bytes = Get-PrefetchBytes -Root $Root -Id $Id
        if (-not $seen) {
            $seen = [pscustomobject]@{ Bytes = $bytes; Grew = (Get-Item -LiteralPath $mark).LastWriteTime; Checked = $now }
            $script:prefetchSeen[$Id] = $seen
        }
        # Fewer bytes than before means a partial file was renamed or moved:
        # start counting again from here rather than reading it as a stall.
        if ($bytes -ne $seen.Bytes) { $seen.Bytes = $bytes; $seen.Grew = $now }
        $seen.Checked = $now
        ($now - $seen.Grew).TotalSeconds -ge $StallSec
    }
    function Get-PrefetchStallNote([string]$Id, [int]$StallSec) {
        "[winget]   $Id : its download had not grown for $([math]::Round($StallSec / 60, 1)) min (or ran 30 min) - stopped; winget downloads it during the install."
    }
    # Ends the `winget download` of $Id started for this run, or all of them.
    function Stop-PrefetchDownload([string]$Root, [string]$Id) {
        if (-not $Root) { return }
        $dir = if ($Id) { Join-Path $Root $Id } else { $Root }
        $pattern = [regex]::Escape($dir) + $(if ($Id) { '(["\s]|$)' } else { '' })
        Get-CimInstance Win32_Process -Filter "Name = 'winget.exe'" -ErrorAction SilentlyContinue |
            Where-Object { "$($_.CommandLine)" -match $pattern } |
            ForEach-Object { & taskkill.exe /T /F /PID $_.ProcessId 2>&1 | Out-Null }
    }
}
. $script:prefetchHelpers
function Start-Prefetch {
    param([string[]]$Ids)
    if (-not $Ids.Count -or $env:UPKEEP_NO_PREFETCH -eq '1' -or $env:UPKEEP_WINGET_SERIAL -eq '1') { return }
    $root = Join-Path $env:TEMP ('Upkeep_prefetch_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    New-Item -ItemType Directory -Path $root -Force | Out-Null
    $pool = [runspacefactory]::CreateRunspacePool(1, 4)
    $pool.Open()
    $prelude = Get-WingetPrelude
    $jobs = foreach ($id in $Ids) {
        $ps = [powershell]::Create()
        $ps.RunspacePool = $pool
        [void]$ps.AddScript("param(`$Id, `$Root, `$Cache)`n" + $prelude + {
                $started = Get-Date
                # When this download began (four run at a time; the rest queue).
                Set-Content -LiteralPath (Join-Path $Root "$Id.started") -Value '' -Encoding ASCII
                $dir = Join-Path $Root $Id
                $ok = $false
                try {
                    $null = winget download --id $Id --exact -d $dir --accept-source-agreements --accept-package-agreements --disable-interactivity 2>&1 | Out-String
                    $yaml = Get-ChildItem -LiteralPath $dir -Filter *.yaml -ErrorAction SilentlyContinue | Select-Object -First 1
                    $file = Get-ChildItem -LiteralPath $dir -File -ErrorAction SilentlyContinue | Where-Object { $_.Extension -ne '.yaml' } | Select-Object -First 1
                    if ($yaml -and $file) {
                        $text = Get-Content -LiteralPath $yaml.FullName -Raw
                        $sha = [regex]::Match($text, '(?m)^[\s-]*InstallerSha256:\s*([0-9A-Fa-f]{64})').Groups[1].Value.ToLower()
                        $ver = [regex]::Match($text, '(?m)^\s*PackageVersion:\s*''?"?([^''"\r\n]+)').Groups[1].Value.Trim()
                        if ($sha -and $ver) {
                            $dest = Join-Path $Cache "$Id.$ver"
                            New-Item -ItemType Directory -Path $dest -Force | Out-Null
                            Move-Item -LiteralPath $file.FullName -Destination (Join-Path $dest $sha) -Force
                            $ok = $true
                        }
                    }
                } catch {}
                # The marker tells both lanes this package may start.
                Set-Content -LiteralPath (Join-Path $Root "$Id.ready") -Value $ok -Encoding ASCII
                [pscustomobject]@{ Id = $Id; Ok = $ok; Seconds = ((Get-Date) - $started).TotalSeconds }
            }.ToString()).AddArgument($id).AddArgument($root).AddArgument((Join-Path $env:TEMP 'WinGet'))
        [pscustomobject]@{ Id = $id; PS = $ps; Handle = $ps.BeginInvoke() }
    }
    $script:prefetch = [pscustomobject]@{ Root = $root; Pool = $pool; Jobs = @($jobs); Ids = $Ids }
    Write-Host "[winget] Downloading $($Ids.Count) package(s) ahead, 4 at a time; each installs as its download finishes."
}

# The next of $Ids whose download has finished; waits for one (up to
# $MaxWaitSec, then takes the first anyway so winget downloads it itself).
function Get-NextReady {
    param([System.Collections.ArrayList]$Ids, [int]$MaxWaitSec = 900, [scriptblock]$WhileWaiting)
    if (-not $Ids.Count) { return $null }
    if (-not $script:prefetch) { $id = $Ids[0]; $Ids.RemoveAt(0); return $id }
    $deadline = (Get-Date).AddSeconds($MaxWaitSec)
    while ($true) {
        foreach ($id in @($Ids)) {
            if (Test-Path -LiteralPath (Join-Path $script:prefetch.Root "$id.ready")) { [void]$Ids.Remove($id); return $id }
        }
        foreach ($id in @($Ids)) {
            if (Test-PrefetchStalled -Root $script:prefetch.Root -Id $id -StallSec $script:prefetchStallSec -MaxSec $script:prefetchMaxSec) {
                Stop-PrefetchDownload -Root $script:prefetch.Root -Id $id
                Write-StepOutput (Get-PrefetchStallNote -Id $id -StallSec $script:prefetchStallSec)
                [void]$Ids.Remove($id); return $id
            }
        }
        if ((Get-Date) -gt $deadline) { $id = $Ids[0]; $Ids.RemoveAt(0); return $id }
        if ($WhileWaiting) { & $WhileWaiting }
        Start-Sleep -Milliseconds 500
    }
}

function Stop-Prefetch {
    if (-not $script:prefetch) { return }
    # Every package is installed by now: a download still running is no use.
    $running = @($script:prefetch.Jobs | Where-Object { -not $_.Handle.IsCompleted })
    if ($running.Count) {
        Stop-PrefetchDownload -Root $script:prefetch.Root
        $until = (Get-Date).AddSeconds(10)
        while ((Get-Date) -lt $until -and @($running | Where-Object { -not $_.Handle.IsCompleted }).Count) { Start-Sleep -Milliseconds 200 }
    }
    $ok = 0
    $left = 0
    foreach ($j in $script:prefetch.Jobs) {
        if (-not $j.Handle.IsCompleted) {
            # Not waited on (EndInvoke or Close would block); ends with the step.
            $left++
            $null = $j.PS.BeginStop($null, $null)
            continue
        }
        try { $r = @($j.PS.EndInvoke($j.Handle))[-1]; if ($r.Ok) { $ok++ } } catch {}
        $j.PS.Dispose()
    }
    if (-not $left) { $script:prefetch.Pool.Close() }
    Write-StepOutput "[winget] Downloaded ahead: $ok of $($script:prefetch.Ids.Count) package(s); the rest were downloaded by winget itself."
    Remove-Item -LiteralPath $script:prefetch.Root -Recurse -Force -ErrorAction SilentlyContinue
}

# --- Quick topgrade steps during winget ------------------------------------
# topgrade's language and tool updaters don't install anything through
# Windows Installer, so they can run while winget installs - except a tool
# that winget is about to replace in the same run (pip while Python updates).
# The main topgrade run later skips the steps done here.
$script:quickSteps = [ordered]@{
    'rustup' = '^Rustlang\.Rustup$'; 'cargo' = '^Rustlang\.Rustup$'
    'juliaup' = '^Julialang\.'; 'julia' = '^Julialang\.'
    'pip3' = '^Python\.Python\.'; 'pnpm' = '^(pnpm\.pnpm|OpenJS\.NodeJS.*)$'
    'github_cli_extensions' = '^GitHub\.cli$'; 'github_cli_skills' = '^GitHub\.cli$'
    'claude_code_plugins' = '^$'; 'miktex' = '^MiKTeX\.'
    'vscode' = '^Microsoft\.VisualStudioCode$'; 'antigravity_ide' = '^Google\.Antigravity'
    'opencode' = '(opencode|^OpenJS\.NodeJS)'
}
# Not tailscale: `tailscale update` replaces the binary winget installed.
# The main topgrade run decides on it from winget's list of tracked apps
# (steps\Protect-InUsePackages.ps1).
# MiKTeX's check took 19 of these steps' 41 seconds (2026-12-25), so it runs in
# a topgrade of its own, next to the others.
$script:quickApart = @('miktex')
$script:quick = @()
function Start-QuickTopgrade {
    param([string[]]$PendingIds)
    if (-not $TopgradeConfig -or -not (Test-Path -LiteralPath $TopgradeConfig)) { return }
    # Not skipped in selection mode: Review and update always runs in it, so
    # these steps never ran alongside winget from the dashboard (1.8.9 to 1.9.7).
    # A tool deselected in the review is not updated by winget either.
    if ($RetryFailed -or $env:DASHBOARD_SKIP_OTHER_APPS -eq '1' -or $env:UPKEEP_WINGET_SERIAL -eq '1') { return }
    # UPKEEP_NO_TOPGRADE: the engine found topgrade missing or unable to start.
    if ($env:UPKEEP_NO_TOPGRADE -eq '1' -or -not (Get-Command topgrade -ErrorAction SilentlyContinue)) { return }
    $steps = @($script:quickSteps.Keys | Where-Object {
            $pattern = $script:quickSteps[$_]
            -not @($PendingIds | Where-Object { $_ -match $pattern }).Count
        })
    if (-not $steps.Count) { return }
    $wrapper = Join-Path $PSScriptRoot 'Invoke-Topgrade.ps1'
    $groups = @(
        , @($steps | Where-Object { $script:quickApart -notcontains $_ })
        , @($steps | Where-Object { $script:quickApart -contains $_ })
    )
    foreach ($group in $groups) {
        if (-not $group.Count) { continue }
        $out = Join-Path $env:TEMP ("Upkeep_quicktg_{0}.txt" -f [guid]::NewGuid().ToString('N').Substring(0, 8))
        $arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$wrapper`" -ConfigPath `"$TopgradeConfig`" -LogFile `"$out.log`" -TimeoutMin 15 -ExtraArguments `"--only $($group -join ' ')`""
        try {
            $p = Start-Process -FilePath 'powershell.exe' -ArgumentList $arguments -WindowStyle Hidden -PassThru `
                -RedirectStandardOutput $out -RedirectStandardError "$out.err" -ErrorAction Stop
            # Read the handle now: without it, .NET reports no ExitCode once the
            # process has exited ("exit ()" on the test laptop, 2026-11-07).
            $null = $p.Handle
            $script:quick += [pscustomobject]@{ Process = $p; Out = $out; Steps = $group }
        } catch {}
    }
    if ($script:quick.Count) {
        Write-Host "[topgrade] Running $(@($script:quick | ForEach-Object { $_.Steps }) -join ', ') alongside winget."
    }
}
function Complete-QuickTopgrade {
    if (-not $script:quick.Count) { return }
    # Longer than the wrapper's own 15 minutes, so that it normally stops
    # topgrade itself and says so in the log.
    $deadline = (Get-Date).AddMinutes(17)
    $exit = 0
    foreach ($q in $script:quick) {
        $left = [math]::Max(0, [int]($deadline - (Get-Date)).TotalMilliseconds)
        if (-not $q.Process.WaitForExit($left)) {
            # The whole tree: killing only the wrapper left topgrade running for
            # days, and an update started over SSH never ended (2026-12-25).
            try { & taskkill.exe /T /F /PID $q.Process.Id 2>&1 | Out-Null; $null = $q.Process.WaitForExit(5000) } catch {}
        }
        # The wrapper's own log is UTF-8. Its redirected console output is in the
        # hidden window's code page, which turned topgrade's lines and check marks
        # into "??" and similar.
        $lines = @(Get-Content -LiteralPath "$($q.Out).log" -Encoding UTF8 -ErrorAction SilentlyContinue)
        if (-not $lines.Count) { $lines = @(Get-Content -LiteralPath $q.Out -ErrorAction SilentlyContinue) }
        $lines += @(Get-Content -LiteralPath "$($q.Out).err" -ErrorAction SilentlyContinue)
        Write-StepOutput ($lines | Where-Object { $_ -ne $null })
        Write-StepOutput ("[topgrade] Done alongside winget: $($q.Steps -join ', ') (exit $($q.Process.ExitCode)).")
        if ($exit -eq 0) { $exit = $q.Process.ExitCode }
        Remove-Item -LiteralPath $q.Out, "$($q.Out).err", "$($q.Out).log" -ErrorAction SilentlyContinue
    }
    # The main topgrade run skips these.
    $tgDir = Join-Path $env:LOCALAPPDATA 'SystemUpdate'
    New-Item -ItemType Directory -Path $tgDir -Force | Out-Null
    "--disable $(@($script:quick | ForEach-Object { $_.Steps }) -join ' ')" | Set-Content -LiteralPath (Join-Path $tgDir 'topgrade-quick-args.txt') -Encoding ASCII
    # A failed step here must still show in the topgrade row.
    "$exit" | Set-Content -LiteralPath (Join-Path $tgDir 'topgrade-quick-exit.txt') -Encoding ASCII
}

$reportDir = Join-Path $env:LOCALAPPDATA 'Upkeep\Reports'
New-Item -ItemType Directory -Path $reportDir -Force | Out-Null
$retryPath = Join-Path $reportDir 'winget-failed.json'
$manualPath = Join-Path $reportDir 'manual-updates-winget.json'
Remove-Item -LiteralPath $manualPath -ErrorAction SilentlyContinue
# Every package winget has updated on this PC, kept across runs. The
# Chocolatey step holds the same apps back (steps\Protect-InUsePackages.ps1),
# so an app installed by both managers is not installed twice.
function Save-WingetOwned {
    param([string[]]$Updated)
    if (-not $Updated.Count) { return }
    $ownedPath = Join-Path $env:LOCALAPPDATA 'Upkeep\winget-owned.json'
    # ForEach-Object unrolls: Windows PowerShell 5.1 emits a JSON array as one object.
    $owned = @(try { Get-Content -LiteralPath $ownedPath -Raw -ErrorAction Stop | ConvertFrom-Json | ForEach-Object { $_ } } catch { })
    $all = @(@($owned) + @($Updated) | Where-Object { $_ } | Sort-Object -Unique)
    try { ConvertTo-Json -InputObject $all | Set-Content -LiteralPath $ownedPath -Encoding UTF8 } catch {}
}
# id -> why winget can't update it here, and what to do instead.
$manual = [ordered]@{}
function Add-ManualUpdate {
    param([string]$Id, [string]$Reason, [string]$Fix,
        # Installs once the program is closed: the monitor keeps counting it.
        [switch]$InUse)
    $manual[$Id] = [pscustomobject]@{
        InUse = [bool]$InUse
        Source = 'winget'; Id = $Id; Name = $before[$Id].Name
        Current = $before[$Id].Current; Available = $before[$Id].Available
        Reason = $Reason; Fix = $Fix
    }
    Write-Host "[winget]   $Id : needs a manual update ($Reason) - listed at the end of the run."
}
# Lists a failure this PC can't fix, or only once a program is closed, for a
# manual update. $false when the failure is something else.
function Add-KnownBlock {
    param([string]$Id, [int]$ExitCode, [string]$Output)
    # 0x8A150011: the publisher replaced the file after winget recorded its
    # SHA-256 (Thorium, 2026-12-13: winget's record was made at 05:59 UTC, the
    # file was replaced at 13:24). The check is never skipped.
    if ($ExitCode -eq -1978335215) {
        Add-ManualUpdate -Id $Id -Reason "the publisher's file is not the one winget checked (its SHA-256 differs), so it was not installed" `
            -Fix 'Nothing to fix on this PC. It installs on a later run, once winget has checked the new file.'
        return $true
    }
    # A portable package's exe can't be replaced while it runs (uv started by
    # MCP servers, 2026-12-11 and -12).
    $locked = [regex]::Match($Output, 'remove: [^"\r\n]*"([^"\r\n]+)"').Groups[1].Value
    if ($locked) {
        $users = @(Get-FolderProcesses -Folder (Split-Path $locked))
        if ($users.Count) {
            Add-ManualUpdate -InUse -Id $Id -Reason "it is in use by $(Format-ProcessCounts $users)" `
                -Fix "Close the programs that started it (for uv: MCP servers and notebooks), then run: winget upgrade --id $Id -e"
            return $true
        }
    }
    # OBS's installer: 5 = OBS is running, 6 = another program has its virtual
    # camera or capture files open (mp-installer.nsi in obsproject/bouf).
    if ($Id -eq 'OBSProject.OBSStudio' -and $ExitCode -in -1978335226, -1978334959 -and $Output -match '(?m):\s*([56])\s*$') {
        $why = if ($Matches[1] -eq '5') { 'OBS is running' } else { "another program is using OBS's virtual camera or capture files" }
        $close = 'OBS, and apps that use a camera or that OBS records (browsers, Discord, games)'
        # NVIDIA Broadcast kept it open on 2026-12-30: name the program.
        $users = @(if ($Matches[1] -eq '6') { Get-ModuleUsers 'obs-virtualcam-module64.dll', 'obs-virtualcam-module32.dll', 'graphics-hook64.dll', 'graphics-hook32.dll' })
        if ($users.Count) {
            $close = Format-ProcessCounts $users
            $why += ": $close"
        }
        Add-ManualUpdate -InUse -Id $Id -Reason $why `
            -Fix "Close $close, then run: winget upgrade --id $Id -e"
        return $true
    }
    # 0x8A150101, 0x8A150103, 0x8A150111: the package's own list of exit codes
    # says the app, or a file of it, is in use (OBS, 2026-12-30).
    if ($ExitCode -in -1978334975, -1978334973, -1978334959) {
        Add-ManualUpdate -InUse -Id $Id -Reason 'the app, or a program using its files, is open' `
            -Fix "Close it, also from the system tray, then run: winget upgrade --id $Id -e"
        return $true
    }
    $false
}
# 0x80072EE7: the name of the download server did not resolve. winget shows only
# "InternetOpenUrl() failed", so name the server (Antigravity CLI, 2026-12-25:
# one host failed while every other download worked).
function Write-NameNotResolved {
    param([string]$Id, [int]$ExitCode, [string]$Output)
    if ($ExitCode -ne -2147012889 -and $Output -notmatch '0x80072ee7') { return }
    $server = [regex]::Match($Output, 'https?://([^/\s]+)').Groups[1].Value
    if (-not $server) { $server = 'the download server' }
    Write-Host "[winget]   $Id : this PC could not find the address of $server. If other downloads work, a DNS filter, the hosts file or a VPN may be blocking it."
}
# Packages whose installer returned success while Windows kept listing the old
# version, recorded as id -> the version winget offered. Logitech G HUB does
# this every run: its bootstrapper exits 0 and the ARP version never moves, so
# each run spent 1-3 minutes on it, twice (first pass and recheck), for
# nothing. While winget still offers that same version, it is listed for a
# manual update without running the installer again. A newer version clears it.
$noopPath = Join-Path $reportDir 'winget-noop-installs.json'
$noop = @{}
if (Test-Path -LiteralPath $noopPath) {
    try {
        $saved = Get-Content -LiteralPath $noopPath -Raw | ConvertFrom-Json
        foreach ($prop in $saved.PSObject.Properties) { $noop[$prop.Name] = "$($prop.Value)" }
    } catch {}
}
$retryIds = @()
if ($RetryFailed) {
    if (-not (Test-Path -LiteralPath $retryPath)) { Write-Host 'No previous failed-app report.'; exit 2 }
    $retryIds = @((Get-Content -LiteralPath $retryPath -Raw | ConvertFrom-Json))
    if (-not $retryIds.Count) { Write-Host 'No failed apps to retry.'; exit 0 }
}
Show-PendingResult
Write-Host '[winget] Checking for pending upgrades...'
$before = Invoke-OneListing { Get-PendingUpgrades }
# Everything winget tracks on this PC, not only what has an update now.
# steps\Protect-InUsePackages.ps1 reads it before topgrade: Chocolatey leaves
# those apps to winget, and topgrade skips steps that replace a binary winget
# installed (topgrade itself, Tailscale, WSL, uv). Listed in the background
# so it costs this step no time; the file is complete long before topgrade.
# Started after the scan above, not during it: winget's index does not
# take two listings at once well (UniGetUI serialises its winget calls).
if ($TopgradeConfig -and -not $RetryFailed) {
    $listPath = Join-Path $env:LOCALAPPDATA 'Upkeep\winget-list.txt'
    try {
        New-Item -ItemType Directory -Path (Split-Path $listPath) -Force | Out-Null
        Remove-Item -LiteralPath $listPath -ErrorAction SilentlyContinue
        $wingetExe = (Get-Command winget -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
        $null = Start-Process -FilePath $wingetExe -WindowStyle Hidden -PassThru -ErrorAction Stop `
            -ArgumentList @('list', '--source', 'winget', '--accept-source-agreements', '--disable-interactivity') `
            -RedirectStandardOutput $listPath -RedirectStandardError "$listPath.err"
    } catch {}
}
if ($RetryFailed) {
    foreach ($key in @($before.Keys)) { if ($retryIds -notcontains $key) { $before.Remove($key) } }
}
ConvertTo-Json -InputObject @($before.Keys) | Set-Content -LiteralPath $retryPath -Encoding UTF8
Write-Host "[winget] $($before.Count) package(s) have upgrades available."
if ($userMode -and -not $RetryFailed -and -not $selectionMode) {
    $machine = @(try { (Get-PendingUpgrades -Scope 'machine').Keys } catch { })
    if ($machine.Count) {
        Write-Host "[portable] $($machine.Count) machine-wide app(s) also have updates, which need administrator rights: $(@($machine | Sort-Object) -join ', '). The installed Upkeep updates them."
    }
}
$skipNoop = @($before.Keys | Where-Object { $noop.ContainsKey($_) -and $noop[$_] -eq $before[$_].Available })
Start-QuickTopgrade -PendingIds @($before.Keys)
foreach ($id in $skipNoop) {
    Write-Host "[winget] $id : not run again - last run its installer reported success for $($before[$id].Available) but the installed version did not change."
}

Write-Host '[winget] Upgrading winget packages silently...'
$upgradeExit = 0
# Output is shown and logged as each package finishes, not once at the end:
# a single slow installer (Rust's MSI took 19 minutes) otherwise leaves the
# dashboard silent long enough to look hung, and a run stopped mid-pass then
# left no log at all.
function Write-StepOutput {
    param([string[]]$Lines)
    $Lines | Write-Host
    if ($LogFile) {
        try { $Lines | Out-File -FilePath $LogFile -Append -Encoding utf8 } catch {}
    }
}
# `--all` would still reinstall anything the inventory filtered out, so any
# exclusion switches to per-package upgrades of exactly what is listed.
# Apps that must be closed first, or that update themselves, need the same.
$special = @($before.Keys | Where-Object { $script:closeBeforeUpgrade.ContainsKey($_) -or $script:selfUpdating.ContainsKey($_) -or $script:blockedWhileInUse.ContainsKey($_) })
# Per-package exit codes from the first pass, so the recheck below does not
# run an installer a second time when it already returned success.
$firstExit = @{}
# Packages the normal-user lane tried, with how that ended.
$userTried = @{}
# Portable apps installed for this account: updated by the normal-user lane.
$userIds = @()
if (-not $userMode -and -not $NoDeelevatedRetry -and $env:UPKEEP_WINGET_SERIAL -ne '1' -and (Test-Elevated)) {
    $userIds = @($before.Keys | Where-Object { $special -notcontains $_ -and $skipNoop -notcontains $_ -and $_ -ne 'Balena.Etcher' -and $_ -ne $script:wingetItself -and (Test-WingetPortable -Id $_) })
}
# Packaged apps (MSIX) that winget staged while the app was open: "Successfully
# installed. Restart the application to complete the upgrade." ChatGPT on
# the test laptop, 2026-11-03. Windows swaps the version in when the app restarts.
$restartPending = @{}
if ($userMode -or $RetryFailed -or $selectionMode -or $ignoredIds.Count -gt 0 -or $script:versionGuarded.Count -gt 0 -or $before.ContainsKey('Balena.Etcher') -or $before.ContainsKey($script:wingetItself) -or $special.Count -gt 0 -or $userIds.Count -gt 0 -or $skipNoop.Count -gt 0 -or $script:launcherNoted.Count -gt 0 -or ($env:UPKEEP_WINGET_SERIAL -ne '1' -and $before.Count -ge 2)) {
    $ids = @($before.Keys | Where-Object { $_ -ne 'ElectronicArts.EADesktop' -and $skipNoop -notcontains $_ })
    $script:done = 0
    $script:total = $ids.Count
    $script:busy = @()
    function Complete-Attempt {
        param([string]$Id, $Attempt, [double]$Seconds, [string]$Lane = '')
        Write-StepOutput $Attempt.Output
        Write-StepOutput ("[winget] ({0}/{1}) {2} finished in {3:N0}s (exit {4}){5}." -f $script:done, $script:total, $Id, $Seconds, $Attempt.ExitCode, $Lane)
        if (-not $Attempt.PSObject.Properties['InUse']) { $script:firstExit[$Id] = $Attempt.ExitCode }
        if ("$($Attempt.Output)" -match 'Restart the application to complete') { $script:restartPending[$Id] = $true }
        if ($Attempt.ExitCode -ne 0) { $script:upgradeExit = $Attempt.ExitCode }
        if ($Id -eq $script:wingetItself -and $Attempt.ExitCode -eq 0) { $script:wingetReplaced = $true }
    }
    function Show-LaneTwo {
        param([switch]$Wait)
        foreach ($r in @(Receive-LaneTwo -Lane $script:lane -Wait:$Wait)) {
            if (Test-InstallerBusy $r) {
                Write-StepOutput "[winget]   $($r.Id) : another installation was in progress - installing it again after the others."
                $script:busy += $r.Id
                continue
            }
            $script:done++
            Write-StepOutput "[winget] ($($script:done)/$($script:total)) $($r.Id) $($before[$r.Id].Current) -> $($before[$r.Id].Available) (second lane)..."
            Complete-Attempt -Id $r.Id -Attempt $r -Seconds $r.Seconds -Lane ', second lane'
        }
    }

    function Show-UserLane {
        param([switch]$Wait)
        foreach ($r in @(Receive-LaneTwo -Lane $script:userLane -Wait:$Wait)) {
            $script:userTried[$r.Id] = $r.Status
            $script:done++
            Write-StepOutput "[winget] ($($script:done)/$($script:total)) $($r.Id) $($before[$r.Id].Current) -> $($before[$r.Id].Available) (as your normal user)..."
            Complete-Attempt -Id $r.Id -Attempt $r -Seconds $r.Seconds -Lane ', as your normal user'
        }
    }
    function Show-Lanes { if ($script:lane) { Show-LaneTwo }; if ($script:userLane) { Show-UserLane } }

    $script:userLane = $null
    if ($userIds.Count) {
        Write-StepOutput "[winget] $($userIds.Count) of $($ids.Count) package(s) are portable apps of your account: updated without administrator rights, alongside the rest."
        $script:userLane = Start-UserLane -Ids $userIds
    }

    # Lane two: packages whose installer does not go through Windows Installer.
    # Apps with special handling (closed first, held while in use, updating
    # themselves, run as the normal user, winget itself) stay in lane one.
    $laneTwo = @()
    if ($env:UPKEEP_WINGET_SERIAL -ne '1' -and $ids.Count -ge 2) {
        $plain = @($ids | Where-Object { $userIds -notcontains $_ -and $special -notcontains $_ -and $_ -ne 'Balena.Etcher' -and $_ -ne $script:wingetItself })
        if ($plain.Count) {
            $types = Get-InstallerTypes -Ids $plain
            $laneTwo = @($plain | Where-Object { $script:laneTwoTypes -contains $types[$_] })
        }
    }
    $laneOne = @($ids | Where-Object { $laneTwo -notcontains $_ -and $userIds -notcontains $_ })
    # Packages with special handling run first, in order; the rest as their downloads finish.
    $firstOne = @($laneOne | Where-Object { $special -contains $_ -or $_ -eq 'Balena.Etcher' -or $_ -eq $script:wingetItself })
    $readyOne = New-Object System.Collections.ArrayList
    foreach ($x in $laneOne) { if ($firstOne -notcontains $x) { [void]$readyOne.Add($x) } }
    if ($ids.Count -ge 2) { Start-Prefetch -Ids @($ids | Where-Object { $firstOne -notcontains $_ -and $userIds -notcontains $_ }) }
    $readyDir = if ($script:prefetch) { $script:prefetch.Root } else { '' }
    $script:lane = $null
    if ($laneTwo.Count) {
        Write-StepOutput "[winget] $($laneTwo.Count) of $($ids.Count) package(s) install in a second lane, alongside the rest: their installers don't use Windows Installer."
        $script:lane = Start-LaneTwo -Ids $laneTwo -ReadyDir $readyDir
    }
    $order = New-Object System.Collections.ArrayList
    foreach ($x in $firstOne) { [void]$order.Add($x) }
    while ($order.Count -or $readyOne.Count) {
        if ($order.Count) { $id = $order[0]; $order.RemoveAt(0) }
        else { $id = Get-NextReady -Ids $readyOne -WhileWaiting { Show-Lanes } }
        $script:done++
        $started = Get-Date
        Write-StepOutput "[winget] ($($script:done)/$($script:total)) $id $($before[$id].Current) -> $($before[$id].Available)..."
        $attempt = Invoke-WingetUpgrade -Id $id
        Complete-Attempt -Id $id -Attempt $attempt -Seconds ((Get-Date) - $started).TotalSeconds
        Show-Lanes
    }
    if ($script:lane) {
        Show-LaneTwo -Wait
        $script:lane.PS.Dispose()
    }
    if ($script:userLane) {
        Show-UserLane -Wait
        $script:userLane.PS.Dispose()
    }
    Stop-Prefetch
    # Lane-two installers that ran into an MSI from lane one: one more go, alone.
    foreach ($id in $script:busy) {
        $script:done++
        $started = Get-Date
        Write-StepOutput "[winget] ($($script:done)/$($script:total)) $id $($before[$id].Current) -> $($before[$id].Available) (again, alone)..."
        $attempt = Invoke-WingetUpgrade -Id $id
        Complete-Attempt -Id $id -Attempt $attempt -Seconds ((Get-Date) - $started).TotalSeconds
    }
} else {
    winget upgrade --all --include-unknown --silent --disable-interactivity `
        --accept-source-agreements --accept-package-agreements 2>&1 |
        ForEach-Object { Write-StepOutput $_.ToString() }
    $upgradeExit = $LASTEXITCODE
}

Complete-QuickTopgrade
$after = Get-PendingUpgrades
# App Installer is winget itself. On 2026-10-06 its upgrade returned 0, yet
# every winget query for the rest of the run still listed the old version, so
# it was installed a second time and the winget row read "error". Take the
# installer's success at its word; the next run shows whether it took.
if ($wingetReplaced -and $after.ContainsKey($script:wingetItself)) {
    $after.Remove($script:wingetItself)
    Write-Host "[winget]   $($script:wingetItself) : installer returned success. App Installer is winget itself, so this run's winget can still list the old version; the next run will show whether the update took."
}
$upgraded = @($before.Keys | Where-Object { -not $after.ContainsKey($_) })
$stuck = @($before.Keys | Where-Object { $after.ContainsKey($_) })
ConvertTo-Json -InputObject $stuck | Set-Content -LiteralPath $retryPath -Encoding UTF8

if ($upgraded.Count -gt 0) {
    Write-Host "[winget] Upgraded $($upgraded.Count) package(s): $($upgraded -join ', ')"
}
Save-WingetOwned -Updated $upgraded

if ($stuck.Count -eq 0) {
    if ($upgradeExit -notin @(0, -1978335189)) {
        Write-Host "[error] winget upgrade returned $upgradeExit; see the installer output."
        exit 1
    }
    Write-Host "[result] WinGet: $($upgraded.Count) updated; 0 pending."
    Write-Host '[winget] All pending winget upgrades applied.'
    exit 0
}

# Ask winget package-by-package so we can print the REASON, not just the name.
Write-Host "[winget] $($stuck.Count) package(s) did not upgrade yet; checking each one:"
$notApplicable = @()
$successButPending = @()
foreach ($id in $stuck) {
    if ($script:selfUpdating.ContainsKey($id)) {
        Add-ManualUpdate -Id $id -Reason 'updates itself, not through winget' -Fix $script:selfUpdating[$id]
        continue
    }
    if ($skipNoop -contains $id) {
        $successButPending += $id
        continue
    }
    # The first pass already ran this installer and it returned success;
    # running it again only repeats the same result (G HUB: 183s, 2026-11-03).
    if ($firstExit.ContainsKey($id) -and $firstExit[$id] -eq 0 -and -not $script:selfUpdating.ContainsKey($id)) {
        Write-Host "[winget]   $id : installer returned success; checking the installed version below."
        $successButPending += $id
        continue
    }
    # Already tried as the normal user: that installer may still be running, so
    # never start a second one; any other failure gets the retry below.
    if ($userTried[$id] -eq 'TimedOut') {
        Write-Host "[winget]   $id : the normal-user update did not finish in time and may still be running - not started again."
        continue
    }
    # The first pass already got "needs your normal user" for this package.
    # Running the same installer elevated again only repeats that refusal
    # (1-3 s each, 3-6 packages a run), so go straight to the unelevated retry.
    if ($userTried.ContainsKey($id) -or ($firstExit.ContainsKey($id) -and (Test-RequiresNormalUser -ExitCode $firstExit[$id] -Output ''))) {
        $attempt = [pscustomobject]@{ Output = "first attempt exited $($firstExit[$id])"; ExitCode = -1978335107 }
    } else {
        $attempt = Invoke-WingetUpgrade -Id $id
    }
    $res = $attempt.Output
    $code = $attempt.ExitCode
    if ($LogFile) {
        try { $res | Out-File -FilePath $LogFile -Append -Encoding utf8 } catch {}
    }

    if ($attempt.PSObject.Properties['InUse']) {
        $b = $attempt.InUse
        Add-ManualUpdate -InUse -Id $id -Reason "$($b.Name) is in use by $($b.List)" `
            -Fix "Close Git Bash, terminals and tools running from $($b.Folder) (Claude Code sessions start bash.exe), then run: winget upgrade --id $id -e"
        continue
    }

    # -1978335107 (0x8A15007D): winget refuses to touch a user-scope package
    # while elevated. Our elevation is the whole problem, so drop it and retry.
    if (Test-RequiresNormalUser -ExitCode $code -Output $res) {
        if ($NoDeelevatedRetry) {
            Write-Host "[winget]   $id : user-scope package and we are elevated; unelevated retry disabled."
        } elseif (-not (Test-Elevated)) {
            # Already unelevated and still refused: retrying changes nothing.
            Write-Host "[winget]   $id : winget reports a user-scope conflict, but this run is not elevated."
        } else {
            Write-Host "[winget]   $id : installer requires your normal Windows user; retrying without administrator rights..."
            $deelev = Invoke-Deelevated -Command "winget upgrade --id $id --exact --include-unknown --silent --disable-interactivity --accept-source-agreements --accept-package-agreements"
            if ($null -eq $deelev) {
                Write-Host "[winget]   $id : normal-user worker unavailable. Update this app from a non-administrator terminal. Other updates continue."
            } else {
                $res = $deelev.Output
                $code = $deelev.ExitCode
                # A per-user portable package that replaces its own exe (topgrade's
                # Self update step) fails the same check unelevated: -1978335145,
                # "has been modified" (2026-11-23). Same answer as the elevated path.
                if ($code -ne 0 -and $deelev.Status -ne 'TimedOut' -and
                    ($code -eq -1978335145 -or "$res" -match 'has been modified; to override this check use --force')) {
                    Write-Host "[winget]   $id : portable package was modified since install - retrying unelevated with --force..."
                    $forcedDe = Invoke-Deelevated -Command "winget upgrade --id $id --exact --include-unknown --silent --disable-interactivity --accept-source-agreements --accept-package-agreements --force"
                    if ($null -ne $forcedDe) { $res = $forcedDe.Output; $code = $forcedDe.ExitCode; $deelev = $forcedDe }
                }
                if ($code -eq 0) {
                    Write-Host "[winget]   $id : upgraded unelevated."
                    continue
                }
                if ($deelev.Status -ne 'TimedOut' -and (Add-KnownBlock -Id $id -ExitCode $code -Output $res)) { continue }
                Write-Host "[winget]   $id : $($deelev.Status) - $res"
                Write-NameNotResolved -Id $id -ExitCode $code -Output $res
            }
        }
        # Do not force an installer that explicitly rejects elevation, or start
        # a fallback while an unelevated installer might still be running.
        continue
    }

    # -1978335145: a portable package's exe or shim no longer matches what
    # winget recorded, so it won't replace it without being told to. Nothing
    # about that is recoverable by waiting -- it stays modified forever.
    if ($code -eq -1978335145 -or $res -match 'has been modified; to override this check use --force') {
        Write-Host "[winget]   $id : portable package was modified since install - retrying with --force..."
        $forced = Invoke-WingetUpgrade -Id $id -Extra @('--force')
        $res = $forced.Output
        $code = $forced.ExitCode
        if ($code -eq 0) {
            Write-Host "[winget]   $id : upgraded with --force."
            continue
        }
    }

    # -1978335212 (0x8A150014, NO_APPLICATIONS_FOUND) for a package the
    # inventory just listed as upgradable: winget's upgrade correlation loses
    # some portable packages (yt-dlp.FFmpeg, 2026-10) even unelevated, while
    # `install --force` replaces them fine. Portable only - forcing an install
    # over an MSI/EXE app could leave a second copy.
    if ($code -eq -1978335212 -and (Test-WingetPortable -Id $id)) {
        Write-Host "[winget]   $id : winget cannot match the installed portable package - reinstalling the new version with --force..."
        $out = winget install --id $id --exact --force --silent --disable-interactivity `
            --accept-source-agreements --accept-package-agreements 2>&1 | Out-String
        $res = $out
        $code = $LASTEXITCODE
        if ($LogFile) {
            try { $out | Out-File -FilePath $LogFile -Append -Encoding utf8 } catch {}
        }
        if ($code -eq 0) {
            Write-Host "[winget]   $id : reinstalled at the new version."
            continue
        }
    }

    # PowerShell 7.7 ships in winget only as an MSIX package, and winget can't
    # upgrade the 7.6 MSI install into it: the same NO_APPLICATIONS_FOUND
    # (2026-11-15). Move-PowerShellToMsix.ps1 installs the MSIX, then removes
    # the MSI.
    $pwshMove = Join-Path $PSScriptRoot 'Move-PowerShellToMsix.ps1'
    if ($code -eq -1978335212 -and $id -eq 'Microsoft.PowerShell' -and (Test-Path -LiteralPath $pwshMove)) {
        $move = & $pwshMove -LogFile $LogFile | Select-Object -Last 1
        if ($move.Status -eq 'moved') { continue }
        if ($move.Status -eq 'manual') {
            Add-ManualUpdate -Id $id -Reason $move.Reason -Fix $move.Fix
            continue
        }
        if ($move.Status -eq 'failed') {
            Write-Host "[winget]   $id : could not move PowerShell 7 to the MSIX package: $($move.Detail)"
            continue
        }
    }

    if ($code -ne 0 -and (Add-KnownBlock -Id $id -ExitCode $code -Output $res)) { continue }

    # 0x80190193 / 0x80190194: the publisher's server refuses the download
    # (Intel XTU, 403 on 2026-11-15, from any client). Nothing on this PC can
    # fix that, and it stays broken until the publisher or the winget package
    # fixes the link.
    if ($code -in -2145844845, -2145844844 -or $res -match '0x8019019[34]') {
        $http = if ($code -eq -2145844844 -or $res -match '0x80190194') { '404 Not Found' } else { '403 Forbidden' }
        Add-ManualUpdate -Id $id -Reason "the publisher's download link refuses the download ($http)" `
            -Fix "Nothing to fix on this PC. Upkeep tries again next run; to update now, download it from the publisher's site."
        continue
    }

    # 0x8A15002B = APPINSTALLER_CLI_ERROR_UPDATE_NOT_APPLICABLE (-1978335189)
    if ($code -eq -1978335189 -or $res -match 'No applicable upgrade found') {
        $scope = Get-InstallScope -Id $id
        $move = "$($before[$id].Current) -> $($before[$id].Available)"
        if ($scope -eq 'user') {
            if (Update-UserScopeInno -Id $id) {
                Write-Host "[winget]   $id ($move): updated with its own per-user installer."
                continue
            }
            Add-ManualUpdate -Id $id -Reason 'installed per-user, winget only offers a machine-wide installer' `
                -Fix "Update it from inside the app, or reinstall machine-wide: winget install --id $id -e --scope machine"
        } elseif ($scope -eq 'machine') {
            Add-ManualUpdate -Id $id -Reason 'installed machine-wide, winget only offers a per-user installer' `
                -Fix "Update it from inside the app, or reinstall per-user: winget install --id $id -e --scope user"
        } else {
            Add-ManualUpdate -Id $id -Reason 'no winget installer applies to how it is installed here' `
                -Fix 'Update it from inside the app (it probably updates itself).'
        }
        $notApplicable += $id
    }
    # 0x8A15008E = APPINSTALLER_CLI_ERROR_UPDATE_INSTALL_TECHNOLOGY_MISMATCH
    # (-1978335090), e.g. draw.io dropped its MSI. The code survives localized
    # winget output; the message text does not. Not automated: the uninstall
    # can take the app's settings with it (Sunshine keeps its config in the
    # install folder), so back them up first.
    elseif ($code -eq -1978335090 -or $res -match 'different install technology') {
        Add-ManualUpdate -Id $id -Reason 'the new version uses a different installer type' `
            -Fix "Back up its settings, then reinstall once: winget uninstall --id $id -e; winget install --id $id -e"
    }
    elseif ($code -eq 0) {
        if ($res -match 'Restart the application to complete') { $restartPending[$id] = $true }
        Write-Host "[winget]   $id : installer returned success; checking the installed version below."
        $successButPending += $id
    }
    else {
        $short = ($res -split "`r?`n" | Where-Object { $_ -match '\S' } | Select-Object -Last 1)
        Write-Host "[winget]   $id : exit $code - $short"
        Write-NameNotResolved -Id $id -ExitCode $code -Output $res
    }
}

# Chocolatey sometimes packages the same app with an installer that DOES
# apply. Only ever UPGRADE something choco already manages: if the app isn't
# in choco's local list, `choco upgrade` would happily INSTALL a second,
# parallel copy of it - which is how you end up with the duplicate winget/choco
# tracking this project already fights elsewhere.
if (-not $NoChocoFallback -and $notApplicable.Count -gt 0 -and (Get-Command choco -ErrorAction SilentlyContinue)) {
    $localChoco = @{}
    # NOT --local-only: Chocolatey 2.x REMOVED that argument ("Invalid argument
    # --local-only. This argument has been removed from the list command and
    # cannot be used", verified on 2.7.3, exit 1). It only appeared to work
    # because --limit-output skips argument validation, so the command still
    # produced rows -- meaning one choco patch away from this silently
    # returning nothing and every package reporting "not managed by chocolatey
    # either". Listing local packages is `choco list` outright in 2.x.
    foreach ($line in (choco list --limit-output 2>&1)) {
        $name = ($line -split '\|')[0]
        if ($name) { $localChoco[$name.ToLower()] = $true }
    }

    foreach ($id in $notApplicable) {
        # winget ids are Publisher.Product; choco ids are usually the product
        # in lowercase.
        $guess = ($id -split '\.')[-1].ToLower()
        if (-not $localChoco.ContainsKey($guess)) { continue }
        Write-Host "[winget]   $id : also installed via choco - upgrading '$guess' instead..."
        choco upgrade $guess -y --no-progress 2>&1 | Write-Host
        if ($LASTEXITCODE -eq 0) {
            Write-Host "[winget]   $id : upgraded via chocolatey."
        } else {
            Write-Host "[winget]   $id : chocolatey upgrade returned $LASTEXITCODE."
        }
    }
}

$remaining = Get-PendingUpgrades
foreach ($key in @($remaining.Keys)) { if (-not $before.ContainsKey($key)) { $remaining.Remove($key) } }
if ($wingetReplaced) { $remaining.Remove($script:wingetItself) }
if ($RetryFailed) { foreach ($key in @($remaining.Keys)) { if ($retryIds -notcontains $key) { $remaining.Remove($key) } } }
# The installer said it succeeded twice and Windows still lists the old
# version: the app updates itself after launch or reports its version in a
# form winget can't match (Logitech G HUB, ChatGPT; 2026-10-24 to -28). Running
# the same installer a third time next run changes nothing.
$noopNext = [ordered]@{}
foreach ($id in $successButPending) {
    if ($remaining.ContainsKey($id) -and -not $manual.Contains($id) -and $restartPending.ContainsKey($id)) {
        # Not recorded as a no-op install: it lands once the app restarts.
        Add-ManualUpdate -Id $id -Reason 'winget installed the new version, and Windows switches to it when the app restarts' `
            -Fix 'Close the app completely (including from the system tray) and open it again.'
        continue
    }
    if ($remaining.ContainsKey($id) -and -not $manual.Contains($id)) {
        Add-ManualUpdate -Id $id -Reason 'its installer reports success, but Windows still lists the old version' `
            -Fix 'Open the app once so it can finish updating itself. If winget keeps listing it, use "Ignore this app" under Review and update.'
        $noopNext[$id] = $before[$id].Available
    }
}
# Selection and retry runs only see some packages; keep the others' entries.
if ($selectionMode -or $RetryFailed) {
    foreach ($key in $noop.Keys) { if (-not $before.ContainsKey($key) -and -not $noopNext.Contains($key)) { $noopNext[$key] = $noop[$key] } }
}
if ($noopNext.Count -gt 0) {
    ConvertTo-Json -InputObject ([pscustomobject]$noopNext) | Set-Content -LiteralPath $noopPath -Encoding UTF8
} else {
    Remove-Item -LiteralPath $noopPath -ErrorAction SilentlyContinue
}
# Apps winget can't update here are reported, not failed, and are kept out of
# the retry list: retrying them changes nothing.
$manualLeft = @($remaining.Keys | Where-Object { $manual.Contains($_) })
$failedLeft = @($remaining.Keys | Where-Object { -not $manual.Contains($_) })
ConvertTo-Json -InputObject @($failedLeft) | Set-Content -LiteralPath $retryPath -Encoding UTF8
# Blocked only by a program that is open: install it at the next start.
$atStart = @()
foreach ($id in $manualLeft) {
    $m = $manual[$id]
    if (-not $m.InUse -or -not (Add-PendingInstall -Id $id -Name $m.Name -Current $m.Current -Available $m.Available)) { continue }
    $m | Add-Member -NotePropertyName AtStart -NotePropertyValue $true
    $m.Fix = "Nothing to do: Upkeep installs it when Windows next starts. To update now: $($m.Fix)"
    $atStart += $id
    Write-Host "[winget]   $id : saved - it is installed when Windows next starts."
}
if ($manualLeft.Count -gt 0) {
    ConvertTo-Json -InputObject @($manualLeft | ForEach-Object { $manual[$_] }) -Depth 3 |
        Set-Content -LiteralPath $manualPath -Encoding UTF8
}
$updatedCount = $before.Count - $remaining.Count
Save-WingetOwned -Updated @($before.Keys | Where-Object { -not $remaining.ContainsKey($_) })
if ($failedLeft.Count -gt 0) {
    Write-Host "[result] WinGet: $updatedCount updated; $($failedLeft.Count) failed; $($manualLeft.Count) need a manual update. Successful updates were kept."
    Write-Host "[error] winget could not update $($failedLeft.Count) package(s): $($failedLeft -join ', ')"
    exit 1
}
if ($manualLeft.Count -gt 0) {
    if ($atStart.Count -eq $manualLeft.Count) {
        Write-Host "[result] WinGet: $updatedCount updated; $($atStart.Count) will be installed when Windows next starts."
        exit 4
    }
    Write-Host "[result] WinGet: $updatedCount updated; $($manualLeft.Count) need a manual update (listed at the end of the run)."
    exit 3
}
Write-Host '[winget] All pending packages recovered on retry.'
Write-Host "[result] WinGet: $($before.Count) updated; 0 pending after retries."
exit 0
