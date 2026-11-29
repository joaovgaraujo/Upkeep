# Helpers for the NVIDIA driver scripts. Dot-source; nothing runs on import.

# NVIDIA graphics cards, found by PCI vendor id. A card without a driver (a
# fresh Windows install) is listed as "Microsoft Basic Display Adapter", so
# its name cannot be used. Takes the devices as a parameter for the tests.
function Get-NvidiaGpu {
    param($Devices = @(Get-CimInstance Win32_VideoController -ErrorAction SilentlyContinue))
    @($Devices | Where-Object { $_.PNPDeviceID -match '^PCI\\VEN_10DE&' })
}

# "32.0.16.2140" -> "621.40". Nothing for the Basic Display Adapter, whose
# version is the Windows one.
function Get-NvidiaInstalledVersion {
    param($Gpu)
    if (-not $Gpu -or $Gpu.Name -notmatch 'NVIDIA') { return $null }
    $digits = "$($Gpu.DriverVersion)" -replace '\D', ''
    if ($digits.Length -lt 5) { return $null }
    '{0}.{1}' -f $digits.Substring($digits.Length - 5, 3), $digits.Substring($digits.Length - 2, 2)
}

# NVIDIA publishes separate desktop and notebook packages.
function Test-NotebookPc {
    param($System = (Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue))
    $System.PCSystemType -eq 2
}

function Test-NvidiaDownloadUrl {
    param([string]$Url)
    $u = $null
    if (-not [uri]::TryCreate($Url, [UriKind]::Absolute, [ref]$u)) { return $false }
    $u.Scheme -eq 'https' -and $u.Host -match '(^|\.)nvidia\.com$'
}

# This runs as administrator: only start files NVIDIA signed.
function Test-NvidiaSignature {
    param([Parameter(Mandatory)][string]$Path)
    $s = Get-AuthenticodeSignature -LiteralPath $Path
    $s.Status -eq 'Valid' -and $s.SignerCertificate.Subject -match '(^|,\s*)O="?NVIDIA Corporation"?(,|$)'
}

# True when a driver INF lists this card: its device id alone, or with this
# card's own subsystem id. Older and professional cards are not in the
# package, and NVIDIA's setup would fail on them.
function Test-NvidiaPackageSupports {
    param([Parameter(Mandatory)][string]$DriverDir, [Parameter(Mandatory)][string]$PnpDeviceId)
    $m = [regex]::Match($PnpDeviceId, '^PCI\\VEN_10DE&DEV_([0-9A-F]{4})(?:&SUBSYS_([0-9A-F]{8}))?', 'IgnoreCase')
    if (-not $m.Success) { return $false }
    $tail = if ($m.Groups[2].Success) { "(?:&SUBSYS_$($m.Groups[2].Value))?" } else { '' }
    $pattern = "PCI\\VEN_10DE&DEV_$($m.Groups[1].Value)$tail\s*(?:$|[,;])"
    foreach ($inf in Get-ChildItem -LiteralPath $DriverDir -Filter *.inf -ErrorAction SilentlyContinue) {
        if ((Get-Content -LiteralPath $inf.FullName) -match $pattern) { return $true }
    }
    return $false
}

# Exit code for the driver script, from the installer's own code and the
# driver version Windows reports afterwards: 0 done, 3010 restart to finish,
# 1 failed. NVIDIA's setup returns 1 for "restart required".
function Resolve-NvidiaExit {
    param([int]$SetupExit, [string]$Installed, [string]$Wanted)
    if ($SetupExit -notin @(0, 1, 3010)) { return 1 }
    if ($Installed -eq $Wanted) { if ($SetupExit -eq 0) { return 0 } else { return 3010 } }
    # Not loaded yet: normal when a restart is pending. A bare 1 with the old
    # version still there cannot be told apart from a failure.
    if ($SetupExit -in @(0, 3010)) { return 3010 }
    return 1
}
