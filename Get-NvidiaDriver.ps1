<#
.SYNOPSIS
    Fully automated "clean" NVIDIA driver update - what NVCleanstall's
    Recommended preset does, without its GUI: query NVIDIA's driver service
    for the newest Game Ready (DCH) driver, download it, extract ONLY the
    core components (no GeForce Experience, no telemetry, no bundled extras),
    and run NVIDIA's own installer silently with no reboot.

.DESCRIPTION
    Components kept: Display.Driver, NVI2 (installer core), EULA.txt,
    ListDevices.txt, setup.cfg, setup.exe. Everything else (GFExperience,
    NVApp, PhysX, ShadowPlay, Telemetry, USBC, audio) is not extracted.
    HD audio can be kept with -KeepAudio (needed for sound over HDMI/DP).

    Requires 7-Zip to unpack the driver package (autodiscovered; installed
    via winget if missing). Downloads land in tools\nvidia\ next to this
    script.

.PARAMETER Install
    Actually run the silent install after extracting. Without it, the
    script only downloads + extracts and tells you the setup path.

.PARAMETER KeepAudio
    Also extract HDAudio (sound over HDMI/DisplayPort).

.PARAMETER DryRun
    Only query and print what would be downloaded.

.NOTES
    Exit codes with -Install: 0 = installed or already current; 3010 =
    installed, restart to finish; 2 = no NVIDIA GPU; 4 = the newest driver does
    not cover this card; 1 = failed.
#>
[CmdletBinding()]
param(
    [switch]$Install,
    [switch]$KeepAudio,
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

# ---------------------------------------------------------------------------
# 1. Find the newest driver via NVIDIA's AjaxDriverService.
#    GeForce drivers are unified: one package covers all supported GPUs, so a
#    fixed recent product id works regardless of the exact card (one for
#    desktops, one for notebooks). osID 57 =
#    Windows 10/11 64-bit, dch=1 = modern driver type.
# ---------------------------------------------------------------------------
$lookup = 'https://gfwsl.geforce.com/services_toolkit/services/com/nvidia/services/AjaxDriverService.php' +
    '?func=DriverManualLookup&{0}&osID=57&languageCode=1033&beta=0&isWHQL=1&dltype=-1&dch=1&upCRD=0&qnf=0&sort1=0&numberOfResults=1'

. (Join-Path $PSScriptRoot 'steps\Nvidia-Helpers.ps1')
# The lookup is GPU-agnostic, so without this a PC with only Intel/AMD
# graphics would download the package and run NVIDIA's setup for nothing.
$gpu = @(Get-NvidiaGpu) | Select-Object -First 1
if (-not $gpu) {
    Write-Output "[nvidia] No NVIDIA GPU found on this PC - nothing to install."
    exit 2
}
Write-Output "[nvidia] GPU: $($gpu.Name)"
Write-Output "[nvidia] Querying NVIDIA for the newest Game Ready driver..."
$series = if (Test-NotebookPc) { 'psid=129&pfid=1007' } else { 'psid=127&pfid=995' }
$resp = Invoke-RestMethod -Uri ($lookup -f $series) -TimeoutSec 60
$driver = $resp.IDS[0].downloadInfo
if (-not $driver -or -not $driver.DownloadURL) { throw "NVIDIA lookup returned no driver." }
$version = $driver.Version
if ($version -notmatch '^\d{3}\.\d{2}$') { throw "NVIDIA lookup returned an unexpected version: $version" }
$url = [uri]::UnescapeDataString($driver.DownloadURL)
if (-not (Test-NvidiaDownloadUrl $url)) { throw "NVIDIA lookup returned an unexpected address: $url" }
Write-Output "[nvidia] Newest driver: $version"
Write-Output "[nvidia] Package: $url"

$current = Get-NvidiaInstalledVersion $gpu
if ($current) {
    Write-Output "[nvidia] Installed driver: $current"
    # Never go back: a newer hotfix or Studio driver stays.
    if ([version]$current -ge [version]$version) {
        Write-Output "[nvidia] Already up to date."
        if (-not $DryRun) { exit 0 }
    }
}

if ($DryRun) {
    Write-Output "[nvidia] [dry-run] Would download, extract core components and $(if ($Install) { 'silently install' } else { 'prepare' }) $version."
    exit 0
}

# ---------------------------------------------------------------------------
# 2. Download.
# ---------------------------------------------------------------------------
$workDir = Join-Path $PSScriptRoot 'tools\nvidia'
New-Item -ItemType Directory -Path $workDir -Force | Out-Null
$pkg = Join-Path $workDir ("nvidia_{0}.exe" -f $version)
if (-not (Test-Path $pkg) -or -not (Test-NvidiaSignature $pkg)) {
    Write-Output "[nvidia] Downloading ($($driver.DownloadURLFileSize), this takes a while)..."
    $ProgressPreference = 'SilentlyContinue'
    Invoke-WebRequest -UseBasicParsing -Uri $url -OutFile $pkg
    $ProgressPreference = 'Continue'
    if (-not (Test-NvidiaSignature $pkg)) {
        Remove-Item -LiteralPath $pkg -Force
        throw "The download is incomplete or not signed by NVIDIA. Nothing was installed."
    }
}
Write-Output ("[nvidia] Package ready: {0:N0} MB, signed by NVIDIA" -f ((Get-Item $pkg).Length / 1MB))

# ---------------------------------------------------------------------------
# 3. Extract only the clean core with 7-Zip.
# ---------------------------------------------------------------------------
$sevenZip = @(
    "$env:ProgramFiles\7-Zip\7z.exe",
    "${env:ProgramFiles(x86)}\7-Zip\7z.exe"
) | Where-Object { Test-Path $_ } | Select-Object -First 1
if (-not $sevenZip) {
    Write-Output "[nvidia] 7-Zip not found - installing via winget..."
    & winget install --id 7zip.7zip -e --accept-package-agreements --accept-source-agreements --silent
    $sevenZip = "$env:ProgramFiles\7-Zip\7z.exe"
    if (-not (Test-Path $sevenZip)) { throw "7-Zip could not be installed." }
}

$extractDir = Join-Path $workDir ("extracted_{0}" -f $version)
if (Test-Path $extractDir) { Remove-Item $extractDir -Recurse -Force }
$components = @('Display.Driver', 'NVI2', 'EULA.txt', 'ListDevices.txt', 'setup.cfg', 'setup.exe')
if ($KeepAudio) { $components += 'HDAudio' }
Write-Output "[nvidia] Extracting core components: $($components -join ', ')"
& $sevenZip x -bso0 -bsp0 "-o$extractDir" $pkg $components
if ($LASTEXITCODE -ne 0) { throw "7-Zip extraction failed (exit $LASTEXITCODE)." }

# Drop the telemetry/EULA download references NVCleanstall also strips; the
# installer works without them and phones home less.
$cfg = Join-Path $extractDir 'setup.cfg'
if (Test-Path $cfg) {
    $lines = Get-Content $cfg
    $filtered = $lines | Where-Object {
        $_ -notmatch 'EulaHtmlFile|FunctionalConsentFile|PrivacyPolicyFile'
    }
    if ($filtered.Count -lt $lines.Count) {
        $filtered | Set-Content $cfg -Encoding UTF8
        Write-Output "[nvidia] setup.cfg: removed $($lines.Count - $filtered.Count) telemetry/EULA download reference(s)."
    }
}

$setup = Join-Path $extractDir 'setup.exe'
if (-not (Test-Path $setup)) { throw "setup.exe missing after extraction." }
if (-not (Test-NvidiaSignature $setup)) { throw "The extracted setup.exe is not signed by NVIDIA." }
if (-not (Test-NvidiaPackageSupports -DriverDir (Join-Path $extractDir 'Display.Driver') -PnpDeviceId $gpu.PNPDeviceID)) {
    Remove-Item -LiteralPath $extractDir -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $pkg -Force -ErrorAction SilentlyContinue
    Write-Output "[nvidia] Driver $version does not list this card (an older or professional model). Nothing was installed; get its driver from nvidia.com."
    exit 4
}

# ---------------------------------------------------------------------------
# 4. Install silently (NVIDIA's own installer switches), or hand over.
# ---------------------------------------------------------------------------
if ($Install) {
    Write-Output "[nvidia] Installing $version silently (no reboot). Screen may flicker."
    $proc = Start-Process -FilePath $setup -ArgumentList @('-s', '-noreboot') -PassThru
    $null = $proc.Handle  # makes ExitCode readable after exit (PS 5.1)
    if (-not $proc.WaitForExit(20 * 60 * 1000)) {
        Write-Output "[nvidia] The installer is still running after 20 minutes and was left running. Wait for it, restart the PC, then check again."
        exit 1
    }
    # Windows can take a moment to report the new driver.
    for ($i = 0; $i -lt 12; $i++) {
        $now = Get-NvidiaInstalledVersion (@(Get-NvidiaGpu) | Select-Object -First 1)
        if ($now -eq $version) { break }
        Start-Sleep -Seconds 5
    }
    $code = Resolve-NvidiaExit -SetupExit $proc.ExitCode -Installed "$now" -Wanted $version
    Write-Output "[nvidia] Installer finished (exit code $($proc.ExitCode)). Windows reports driver: $(if ($now) { $now } else { 'none yet' })."
    switch ($code) {
        0       { Write-Output "[nvidia] Driver $version installed." }
        3010    { Write-Output "[nvidia] Restart the PC to finish installing driver $version." }
        default { Write-Output "[nvidia] The driver was not installed, or needs a restart before Windows shows it." }
    }
    if ($code -ne 1) {
        # The package is over 1 GB, and the next driver is a new download.
        Remove-Item -LiteralPath $extractDir -Recurse -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $pkg -Force -ErrorAction SilentlyContinue
    }
    exit $code
} else {
    Write-Output "[nvidia] Clean driver prepared. To install:"
    Write-Output "[nvidia]   `"$setup`" -s -noreboot"
    Write-Output "[nvidia] (or run this script with -Install)"
}
