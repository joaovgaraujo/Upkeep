<#
.SYNOPSIS
    Updates Upkeep itself from its GitHub release. Started by the dashboard.

.DESCRIPTION
    -Stage Prepare: with the dashboard still open, downloads the file for this
    kind of copy (installer, portable zip or no-admin zip) and SHA256SUMS.txt
    from the release, checks the SHA-256, and prints one JSON line.
    Nothing is changed.

    -Stage Apply: run from the staging folder after Prepare. Waits for the
    dashboard to close, checks the SHA-256 again, installs, and opens Upkeep.
    When it fails, it puts the old files back (zip copies), opens Upkeep again
    and leaves the reason in Reports\update-upkeep.log.

    When running elevated, only administrators can write to the staging
    folder: no other program may replace a file an elevated process starts.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateSet('Prepare', 'Apply')][string]$Stage,
    [Parameter(Mandatory)][ValidatePattern('^\d+\.\d+\.\d+$')][string]$Version,
    [Parameter(Mandatory)][string]$Root,
    [string]$Exe,
    [string]$Staging,
    [ValidatePattern('^([0-9a-f]{64})?$')][string]$Sha256,
    [int]$WaitPid,
    [switch]$UserMode
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$Root = $Root.TrimEnd('\')
$releases = 'https://github.com/joaovgaraujo/Upkeep/releases/download'

# A source checkout updates through git, not from a release.
function Get-UpkeepKind {
    param([string]$Root, [bool]$UserMode)
    if (Test-Path -LiteralPath (Join-Path $Root '.git')) { return 'source' }
    if ($UserMode) { return 'noadmin' }
    if (Test-Path -LiteralPath (Join-Path $Root 'unins000.exe')) { return 'installed' }
    return 'portable'
}

function New-StagingDir {
    param([bool]$UserMode)
    $name = 'Upkeep-Update-' + [guid]::NewGuid().ToString('N')
    if ($UserMode) { return (New-Item -ItemType Directory -Path (Join-Path $env:TEMP $name)).FullName }
    $acl = New-Object Security.AccessControl.DirectorySecurity
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($sid in @('S-1-5-18', 'S-1-5-32-544')) {
        $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule((New-Object Security.Principal.SecurityIdentifier($sid)), 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow')))
    }
    # Created with the permissions, so it is never open to others.
    ([IO.Directory]::CreateDirectory((Join-Path $env:ProgramData $name), $acl)).FullName
}

function Get-ExpectedHash {
    param([string]$Sums, [string]$Name)
    $m = [regex]::Match($Sums, '(?im)^([0-9a-f]{64})\s+\*?' + [regex]::Escape($Name) + '\s*$')
    if (-not $m.Success) { throw "The release has no SHA-256 for $Name." }
    $m.Groups[1].Value.ToLowerInvariant()
}

# Replaces the program's own files, and puts them back when one fails. Files
# that are not part of the release (settings.json, Logs, tools) stay.
function Install-UpkeepFiles {
    param([string]$From, [string]$To, [string]$Backup)
    $ErrorActionPreference = 'Stop'  # the rollback depends on it
    $done = New-Object System.Collections.Generic.List[object]
    try {
        foreach ($f in Get-ChildItem -LiteralPath $From -Recurse -File) {
            $rel = $f.FullName.Substring($From.TrimEnd('\').Length + 1)
            $target = Join-Path $To $rel
            $saved = Join-Path $Backup $rel
            $had = Test-Path -LiteralPath $target
            New-Item -ItemType Directory -Path (Split-Path $target), (Split-Path $saved) -Force | Out-Null
            if ($had) { Copy-Item -LiteralPath $target -Destination $saved -Force }
            $done.Add([pscustomobject]@{ Target = $target; Saved = $saved; Had = $had })
            Copy-Item -LiteralPath $f.FullName -Destination $target -Force
        }
    } catch {
        $why = $_.Exception.Message
        $notRestored = @(foreach ($d in $done) {
                try {
                    if ($d.Had) { Copy-Item -LiteralPath $d.Saved -Destination $d.Target -Force }
                    elseif (Test-Path -LiteralPath $d.Target) { Remove-Item -LiteralPath $d.Target -Force }
                } catch { Split-Path $d.Target -Leaf }
            })
        # The file that failed was never changed, so it needs no restoring.
        $notRestored = @($notRestored | Where-Object { $_ -ne (Split-Path $done[-1].Target -Leaf) })
        if ($notRestored) { throw "Files could not be replaced ($why), and these could not be put back: $($notRestored -join ', ')" }
        throw "Files could not be replaced; the old version was put back. $why"
    }
}

$kind = Get-UpkeepKind -Root $Root -UserMode ([bool]$UserMode)
$asset = @{ installed = 'Upkeep-Setup.exe'; portable = 'Upkeep-Portable.zip'; noadmin = 'Upkeep-NoAdmin.zip' }[$kind]

if ($Stage -eq 'Prepare') {
    $dir = $null
    try {
        [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
        if (-not $asset) { throw 'This is a source checkout. Update it with git.' }
        $dir = New-StagingDir -UserMode ([bool]$UserMode)
        $sums = Join-Path $dir 'SHA256SUMS.txt'
        Invoke-WebRequest -UseBasicParsing -Uri "$releases/v$Version/SHA256SUMS.txt" -OutFile $sums -TimeoutSec 60
        $want = Get-ExpectedHash (Get-Content -LiteralPath $sums -Raw) $asset
        $file = Join-Path $dir $asset
        Invoke-WebRequest -UseBasicParsing -Uri "$releases/v$Version/$asset" -OutFile $file -TimeoutSec 600
        if ((Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash.ToLowerInvariant() -ne $want) { throw "The downloaded $asset does not match its SHA-256." }
        # Apply replaces this script's own folder, so it runs from a copy.
        Copy-Item -LiteralPath $PSCommandPath -Destination (Join-Path $dir 'Update-Upkeep.ps1')
        @{ staging = $dir; sha256 = $want } | ConvertTo-Json -Compress
        exit 0
    } catch {
        if ($dir) { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue }
        @{ error = $_.Exception.Message } | ConvertTo-Json -Compress
        exit 1
    }
}

# --- Apply ---------------------------------------------------------------
$logDir = Join-Path $env:LOCALAPPDATA 'Upkeep\Reports'
New-Item -ItemType Directory -Path $logDir -Force | Out-Null
$log = Join-Path $logDir 'update-upkeep.log'
Remove-Item -LiteralPath $log -ErrorAction SilentlyContinue
function Write-Log { param([string]$Text) Add-Content -LiteralPath $log -Value ('{0:yyyy-MM-dd HH:mm:ss} {1}' -f (Get-Date), $Text) -Encoding UTF8 }
$code = 1
try {
    if (-not $asset -or -not $Sha256 -or -not $Exe -or -not $Staging) { throw 'Missing arguments.' }
    if ($WaitPid) {
        $p = Get-Process -Id $WaitPid -ErrorAction SilentlyContinue
        if ($p -and -not $p.WaitForExit(60000)) { throw 'Upkeep did not close. Nothing was installed.' }
    }
    $file = Join-Path $Staging $asset
    if ((Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash.ToLowerInvariant() -ne $Sha256) { throw 'The downloaded file changed. Nothing was installed.' }
    Write-Log "Installing Upkeep $Version ($kind)."
    if ($kind -eq 'installed') {
        $p = Start-Process -FilePath $file -ArgumentList '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', "/DIR=`"$Root`"", "/LOG=`"$(Join-Path $logDir 'update-upkeep-setup.log')`"" -PassThru
        $null = $p.Handle  # makes ExitCode readable after exit (PS 5.1)
        if (-not $p.WaitForExit(300000)) { throw 'The installer did not finish in 5 minutes.' }
        if ($p.ExitCode -ne 0) { throw "The installer ended with code $($p.ExitCode)." }
    } else {
        $zipDir = Join-Path $Staging 'files'
        Expand-Archive -LiteralPath $file -DestinationPath $zipDir
        $bat = @(Get-ChildItem -LiteralPath $zipDir -Recurse -Filter SystemUpdate_Topgrade.bat)
        if ($bat.Count -ne 1) { throw 'The release zip is not laid out as expected.' }
        $from = $bat[0].DirectoryName
        $shipped = Join-Path $from $(if ($kind -eq 'noadmin') { 'Upkeep-NoAdmin.exe' } else { 'Upkeep.exe' })
        if (-not (Test-Path -LiteralPath $shipped)) { throw 'The release zip has no Upkeep exe.' }
        # Keep working when the exe was renamed.
        if ((Split-Path $Exe -Leaf) -ne (Split-Path $shipped -Leaf)) { Rename-Item -LiteralPath $shipped -NewName (Split-Path $Exe -Leaf) }
        # It runs from this folder; Upkeep starts it again when it opens. The
        # installer does this itself.
        $monitor = Join-Path $Root 'UpkeepMonitor.exe'
        if (Test-Path -LiteralPath $monitor) { Start-Process -FilePath $monitor -ArgumentList '--quit' -Wait }
        Install-UpkeepFiles -From $from -To $Root -Backup (Join-Path $Staging 'backup')
    }
    Write-Log 'Done.'
    $code = 0
} catch {
    Write-Log "FAILED: $($_.Exception.Message)"
} finally {
    # Open Upkeep again either way; it shows a FAILED line from the log.
    if ($Exe -and (Test-Path -LiteralPath $Exe)) {
        try { Start-Process -FilePath $Exe -WorkingDirectory $Root } catch { Write-Log "Could not open Upkeep: $($_.Exception.Message)" }
    }
    if ($Staging -and (Split-Path $Staging -Leaf) -match '^Upkeep-Update-[0-9a-f]{32}$') {
        Set-Location $env:SystemRoot
        Remove-Item -LiteralPath $Staging -Recurse -Force -ErrorAction SilentlyContinue
    }
}
exit $code
