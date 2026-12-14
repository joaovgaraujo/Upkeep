<#
.SYNOPSIS
    Checks, at the end of an update run, whether NVIDIA has a newer GPU
    driver than the one installed, and points at NVCleanstall when it does.

.DESCRIPTION
    No other step updates the GPU driver: Windows Update offers old NVIDIA
    builds or none, and winget does not carry the Game Ready driver. On
    2026-11-07 this PC had 621.01 while NVIDIA's newest was 621.14, and no
    run said so. This runs Get-NvidiaDriver.ps1 -DryRun (query only, nothing
    downloaded) and, when a newer driver exists, lists it at the end of the
    run. The dashboard shows an "Open NVCleanstall" button for it.
    Installing stays your call: a driver install blanks the screen and can
    need a restart.

.NOTES
    Exit codes: 0 = current, listed or installed; 2 = no NVIDIA GPU, or NVIDIA
    could not be reached. With -Install also 3010 = restart to finish, 4 = the
    newest driver does not cover the card, 1 = failed.
#>
[CmdletBinding()]
param(
    [string]$LogFile,
    [string]$QueryScript,
    # Install the newer driver instead of only listing it (the NVIDIA driver
    # box on the Update page, off by default).
    [switch]$Install
)
$ErrorActionPreference = 'Continue'
if (-not $QueryScript) { $QueryScript = Join-Path (Split-Path $PSScriptRoot -Parent) 'Get-NvidiaDriver.ps1' }

function Write-Log {
    param([string[]]$Lines)
    $Lines | Write-Host
    if ($LogFile) { try { $Lines | Out-File -FilePath $LogFile -Append -Encoding utf8 } catch {} }
}

$reportDir = Join-Path $env:LOCALAPPDATA 'Upkeep\Reports'
$manualPath = Join-Path $reportDir 'manual-updates-nvidia.json'
Remove-Item -LiteralPath $manualPath -ErrorAction SilentlyContinue

. (Join-Path $PSScriptRoot 'Nvidia-Helpers.ps1')
$gpu = @(Get-NvidiaGpu) | Select-Object -First 1
if (-not $gpu) { exit 2 }
if (-not (Test-Path -LiteralPath $QueryScript)) { Write-Log "[nvidia] Driver check unavailable: $QueryScript is missing."; exit 2 }

$out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $QueryScript -DryRun 2>&1 | Out-String
$newest = [regex]::Match($out, 'Newest driver:\s*(\d+\.\d+)').Groups[1].Value
$installed = [regex]::Match($out, 'Installed driver:\s*(\d+\.\d+)').Groups[1].Value
# A card with no NVIDIA driver at all: anything is newer.
if ($newest -and -not $installed -and $Install) { $installed = '0.0' }
if (-not $newest -or -not $installed) {
    Write-Log "[nvidia] Could not check for a newer driver for $($gpu.Name) (NVIDIA's driver service did not answer)."
    exit 2
}
if ([version]$newest -le [version]$installed) {
    Write-Log "[nvidia] $($gpu.Name): driver $installed is the newest."
    exit 0
}
if ($Install) {
    Write-Log "[nvidia] Installing driver $newest ($($gpu.Name)). The screen can go blank for a moment."
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $QueryScript -Install -KeepAudio 2>&1 | ForEach-Object { Write-Log "$_" }
    $code = $LASTEXITCODE
    if ($code -in @(0, 3010, 4)) { exit $code }
    Write-Log "[nvidia] Driver install failed (exit $code)."
    exit 1
}
Write-Log "[nvidia] Driver update available: $installed -> $newest ($($gpu.Name)). Tick NVIDIA driver on the Update page to install it."
New-Item -ItemType Directory -Path $reportDir -Force | Out-Null
ConvertTo-Json -Depth 3 -InputObject @([pscustomobject]@{
        Source = 'nvidia'; Id = 'NVIDIA driver'; Name = "NVIDIA driver ($($gpu.Name))"
        Current = $installed; Available = $newest
        Reason = 'a graphics driver is installed only when you tick it: the screen can go blank for a moment, and a restart can be needed'
        Fix = 'Tick "NVIDIA driver" on the Update page and run the update, or open NVCleanstall (Tools > Drivers, or the button under the results).'
    }) | Set-Content -LiteralPath $manualPath -Encoding UTF8
exit 0
