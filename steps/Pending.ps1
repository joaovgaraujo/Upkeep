# Updates that could not be installed because a program had the app's files
# open: keep the installer and run it when Windows next starts, before that
# program opens (steps\Install-Pending.ps1). Dot-sourced by Update-WingetApps.ps1.
#
# OBS was blocked by NVIDIA Broadcast, and minutes later by Signal (2026-12-30):
# any program that uses a camera keeps OBS's virtual camera open.
#
# The task runs as SYSTEM, so the installers and the script it runs are kept in
# Program Files, where only administrators can change them, and each installer
# is checked against winget's SHA-256 after it is copied there.

$script:pendingTask = 'Upkeep Pending Installs'
$script:pendingRoot = Join-Path $(if ($env:ProgramW6432) { $env:ProgramW6432 } else { $env:ProgramFiles }) 'Upkeep\Pending'

# What to run for a manifest saved by `winget download`, or $null when Upkeep
# can't be sure how to install it silently.
function Get-PendingCommand {
    param([Parameter(Mandatory)][string]$Manifest)
    # Everything about the installer comes after this line.
    $at = $Manifest.IndexOf("`nInstallers:")
    if ($at -lt 0) { return $null }
    $part = $Manifest.Substring($at)
    $read = {
        param($Name)
        $m = [regex]::Match($part, "(?m)^[\s-]*$($Name):[ \t]*(\S.*?)\s*$")
        if ($m.Success) { $m.Groups[1].Value.Trim('''"') } else { '' }
    }
    $type = (& $read 'InstallerType').ToLower()
    $sha = & $read 'InstallerSha256'
    $silent = & $read 'Silent'
    if ($sha -notmatch '^[0-9A-Fa-f]{64}$') { return $null }
    if ((& $read 'Scope') -eq 'user' -or (& $read 'UpgradeBehavior') -in 'uninstallPrevious', 'deny') { return $null }
    if (-not $silent) {
        $silent = switch ($type) {
            'nullsoft' { '/S' }
            'inno' { '/SP- /VERYSILENT /SUPPRESSMSGBOXES /NORESTART' }
            'burn' { '/quiet /norestart' }
            { $_ -in 'msi', 'wix' } { '/quiet /norestart' }
            default { '' }
        }
    }
    if (-not $silent -or $type -notin 'nullsoft', 'inno', 'burn', 'msi', 'wix', 'exe') { return $null }
    # A placeholder only winget can fill in.
    $arguments = "$silent $(& $read 'Custom')".Trim()
    if ($arguments -match '<[A-Z]+>') { return $null }
    [pscustomobject]@{ Type = $type; Sha256 = $sha.ToUpper(); Arguments = $arguments; ProductCode = (& $read 'ProductCode') }
}

# The app's entry in Windows' list of apps installed for everyone.
function Find-MachineApp {
    param([string]$Name, [string]$Version, [string]$ProductCode)
    foreach ($base in 'HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall', 'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall') {
        foreach ($key in @(Get-ChildItem -LiteralPath $base -ErrorAction SilentlyContinue)) {
            $v = "$($key.GetValue('DisplayVersion'))"
            if (-not $v -or $v -ne $Version) { continue }
            if (($ProductCode -and $key.PSChildName -eq $ProductCode) -or "$($key.GetValue('DisplayName'))" -eq $Name) { return $key.PSPath }
        }
    }
}

# $true when the update will be installed at the next start.
function Add-PendingInstall {
    param([Parameter(Mandatory)][string]$Id, [string]$Name, [string]$Current, [string]$Available)
    if (-not (Test-Elevated)) { return $false }
    $dir = Join-Path $script:pendingRoot $Id
    $jobPath = Join-Path $dir 'job.json'
    $temp = Join-Path $env:TEMP ('Upkeep_pending_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    try {
        $old = try { Get-Content -LiteralPath $jobPath -Raw -ErrorAction Stop | ConvertFrom-Json } catch { $null }
        if (-not $old -or $old.Available -ne $Available -or -not (Test-Path -LiteralPath (Join-Path $dir $old.File))) {
            $null = winget download --id $Id --exact --version $Available --scope machine -d $temp --accept-source-agreements --accept-package-agreements --disable-interactivity 2>&1 | Out-String
            $yaml = @(Get-ChildItem -LiteralPath $temp -Filter *.yaml -File -ErrorAction SilentlyContinue)
            $files = @(Get-ChildItem -LiteralPath $temp -File -ErrorAction SilentlyContinue | Where-Object { $_.Extension -in '.exe', '.msi' })
            # More than one: it brings dependencies, which winget has to handle.
            if ($yaml.Count -ne 1 -or $files.Count -ne 1) { return $false }
            $cmd = Get-PendingCommand (Get-Content -LiteralPath $yaml[0].FullName -Raw -Encoding UTF8)
            if (-not $cmd) { return $false }
            $app = Find-MachineApp -Name $Name -Version $Current -ProductCode $cmd.ProductCode
            if (-not $app) { return $false }
            if (Test-Path -LiteralPath $dir) { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction Stop }
            New-Item -ItemType Directory -Path $dir -Force -ErrorAction Stop | Out-Null
            $file = 'installer' + $files[0].Extension.ToLower()
            $dest = Join-Path $dir $file
            Copy-Item -LiteralPath $files[0].FullName -Destination $dest -ErrorAction Stop
            if ((Get-FileHash -LiteralPath $dest -Algorithm SHA256).Hash -ne $cmd.Sha256) {
                Remove-Item -LiteralPath $dir -Recurse -Force
                return $false
            }
            [pscustomobject]@{ Id = $Id; Name = $Name; Current = $Current; Available = $Available; File = $file; Type = $cmd.Type
                Sha256 = $cmd.Sha256; Arguments = $cmd.Arguments; App = $app; Tries = 0 } |
                ConvertTo-Json | Set-Content -LiteralPath $jobPath -Encoding UTF8 -ErrorAction Stop
        }
        # A copy, so it also works for the portable Upkeep, wherever that is.
        $run = Join-Path $script:pendingRoot 'Install-Pending.ps1'
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'Install-Pending.ps1') -Destination $run -Force -ErrorAction Stop
        # At start-up, and at sign-in for PCs with Fast Startup, where Windows
        # does not count switching on as a start.
        $action = New-ScheduledTaskAction -Execute "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" `
            -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$run`""
        Register-ScheduledTask -TaskName $script:pendingTask -Action $action -Force -ErrorAction Stop `
            -Trigger @((New-ScheduledTaskTrigger -AtStartup), (New-ScheduledTaskTrigger -AtLogOn)) `
            -Principal (New-ScheduledTaskPrincipal -UserId 'S-1-5-18' -LogonType ServiceAccount -RunLevel Highest) `
            -Settings (New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Hours 1) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -Priority 4) `
            -Description 'Installs updates that Upkeep could not install while a program was using the app. Removes itself when done.' | Out-Null
        return $true
    } catch {
        Write-Host "[winget]   $Id : could not be set up to install at the next start: $($_.Exception.Message)"
        return $false
    } finally {
        Remove-Item -LiteralPath $temp -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# Prints what the last start installed, once.
function Show-PendingResult {
    $log = Join-Path $script:pendingRoot 'last.log'
    if (-not (Test-Path -LiteralPath $log)) { return }
    foreach ($line in @(Get-Content -LiteralPath $log -Encoding UTF8 -ErrorAction SilentlyContinue)) { Write-Host "[winget] $line" }
    Remove-Item -LiteralPath $log -Force -ErrorAction SilentlyContinue
}
