<#
.SYNOPSIS
    Looks for updates and prints what it found as one line of JSON. Installs
    nothing. Run by UpkeepMonitor.exe, the notification area icon, as the
    signed-in user.

.DESCRIPTION
    Three sources:
      * winget, through Update-WingetApps.ps1 -InventoryOnly, so apps that are
        pinned, ignored or left to their own updater are left out here too;
      * Windows Update's own last scan. Not a new online scan: Windows does
        that itself, and it can take minutes;
      * the latest Upkeep release on GitHub.

    Apps the last run listed for a manual update are left out while the same
    version is on offer: Upkeep already said it can't install that one. Apps
    that were only open at the time stay in, unless Upkeep already saved the
    update for the next start.

    Output: {"Status":"ok|partial|busy","Items":[{"Key":"...","Name":"..."}]}
    "partial" means a source did not answer. "busy" means an update is running
    and nothing was checked. Key contains the version.
#>
[CmdletBinding()]
param(
    # This Upkeep's version.
    [string]$Version,
    [string]$LockDirectory = (Join-Path $env:TEMP 'SystemUpdate_Topgrade.lock'),
    [string]$ReportDir = (Join-Path $env:LOCALAPPDATA 'Upkeep\Reports'),
    # Tests put a stand-in here.
    [string]$InventoryScript
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
try { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false) } catch {}
if (-not $InventoryScript) { $InventoryScript = Join-Path $PSScriptRoot 'Update-WingetApps.ps1' }

# Same owner check as steps\Manage-EngineLock.ps1. Its second check, the
# command line of other cmd.exe processes, needs administrator rights.
function Test-EngineRunning {
    param([string]$LockDirectory)
    $file = Join-Path $LockDirectory 'owner.json'
    if (-not (Test-Path -LiteralPath $file)) { return $false }
    try {
        $owner = Get-Content -LiteralPath $file -Raw | ConvertFrom-Json
        $p = Get-CimInstance Win32_Process -Filter "ProcessId = $([int]$owner.ProcessId)"
        return [bool]($p -and $p.CreationDate.ToUniversalTime().Ticks.ToString() -eq $owner.Created)
    } catch { return $true }  # being written right now, or Windows did not answer
}

function Read-JsonFile {
    param([string]$Path)
    try { return (Get-Content -LiteralPath $Path -Raw -ErrorAction Stop | ConvertFrom-Json) } catch { return $null }
}

# id -> version Upkeep already knows it can't install here.
function Get-KnownManual {
    param([string]$ReportDir)
    $known = @{}
    $noop = Read-JsonFile (Join-Path $ReportDir 'winget-noop-installs.json')
    if ($noop) { foreach ($p in $noop.PSObject.Properties) { $known[$p.Name] = "$($p.Value)" } }
    # Assigned first: PowerShell 5.1 emits a JSON array as one object.
    $manual = Read-JsonFile (Join-Path $ReportDir 'manual-updates-winget.json')
    foreach ($m in $manual) { if ($m.Id -and (-not $m.InUse -or $m.AtStart)) { $known["$($m.Id)"] = "$($m.Available)" } }
    $known
}

function Get-WindowsUpdates {
    $searcher = (New-Object -ComObject Microsoft.Update.Session).CreateUpdateSearcher()
    $searcher.Online = $false
    foreach ($u in $searcher.Search("IsInstalled=0 and IsHidden=0 and Type='Software'").Updates) {
        # Optional previews, and Defender's definitions: several a day, and
        # Windows installs those by itself.
        if ($u.BrowseOnly) { continue }
        if (@($u.Categories | Where-Object { $_.CategoryID -eq 'e0789628-ce08-4437-be74-2495b842f43b' }).Count) { continue }
        [pscustomobject]@{ Key = "windows:$($u.Identity.UpdateID)@$($u.Identity.RevisionNumber)"; Name = "$($u.Title)" }
    }
}

function Get-LatestUpkeep {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $r = Invoke-RestMethod -UseBasicParsing -Uri 'https://api.github.com/repos/joaovgaraujo/Upkeep/releases/latest' `
        -Headers @{ Accept = 'application/vnd.github+json' } -UserAgent 'Upkeep-release-checker' -TimeoutSec 20
    "$($r.tag_name)".TrimStart('v')
}

if ($MyInvocation.InvocationName -eq '.') { return }

$status = 'ok'
$items = @()
if (Test-EngineRunning $LockDirectory) {
    $status = 'busy'
} else {
    try {
        $said = (& $InventoryScript -InventoryOnly 6>$null | Out-String).Trim().TrimStart([char]0xFEFF)
        # 2 = no winget on this PC: nothing to report, not a failure.
        if ($LASTEXITCODE -ne 2) {
            if ($LASTEXITCODE -ne 0) { throw $said }
            $known = Get-KnownManual $ReportDir
            $apps = ConvertFrom-Json $said
            foreach ($a in $apps) {
                if (-not $a.Id -or $known["$($a.Id)"] -eq $a.Available) { continue }
                $items += [pscustomobject]@{ Key = "winget:$($a.Id)@$($a.Available)"; Name = "$($a.Name) $($a.Available)" }
            }
        }
    } catch { $status = 'partial' }
    # The version without administrator rights can't install these.
    if ($env:UPKEEP_USER_MODE -ne '1') {
        try { $items += @(Get-WindowsUpdates) } catch { $status = 'partial' }
    }
    if ($Version) {
        try {
            $latest = Get-LatestUpkeep
            if ([version]$latest -gt [version]$Version) { $items += [pscustomobject]@{ Key = "upkeep@$latest"; Name = "Upkeep $latest" } }
        } catch { $status = 'partial' }
    }
}
[pscustomobject]@{ Status = $status; Items = @($items) } | ConvertTo-Json -Depth 3 -Compress
exit 0
