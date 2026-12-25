<#
.SYNOPSIS
    Runs topgrade with a watchdog, streaming its output line by line.

.DESCRIPTION
    The inline wrapper this replaces read both pipes with ReadToEndAsync and
    printed them only after topgrade exited, so the dashboard showed nothing
    for up to TimeoutMin minutes and a run stopped mid-way lost all of it.
    Here each line is shown and appended to the log as soon as it arrives,
    and a heartbeat line marks long silent stretches (a slow installer inside
    topgrade) so they don't look like a hang.

    Exit code: topgrade's own exit status, or 1 on timeout / launch failure.

.PARAMETER ConfigPath
    topgrade config passed via --config.

.PARAMETER LogFile
    Optional log to append every line to.

.PARAMETER TimeoutMin
    Kill topgrade (whole tree) after this many minutes.

.PARAMETER HeartbeatSec
    Print a "still running" line after this many seconds without output.

.PARAMETER Executable
    Program to run; tests substitute a fake.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$ConfigPath,
    [string]$LogFile,
    [ValidateRange(1, 600)][int]$TimeoutMin = 45,
    [ValidateRange(1, 3600)][int]$HeartbeatSec = 300,
    [string]$Executable = 'topgrade',
    [string]$ExtraArguments = ''
)

. (Join-Path $PSScriptRoot 'Stream-Process.ps1')

# The first run of a new major version prints its breaking changes and asks
# "Continue?" on the console. Nobody can answer in a hidden window, so every
# topgrade run sat there until its time limit (topgrade 18, 2026-12-18 and -25).
$env:TOPGRADE_SKIP_BRKC_NOTIFY = 'true'

# topgrade 18 dropped two settings Upkeep wrote (2026-12). It printed
# "Failed to deserialize" and ran every step with its defaults, winget and
# Chocolatey included, which this run updates itself. A dry run of one step
# reads the config first; a config it can't read stops here.
if (Test-Path -LiteralPath $ConfigPath) {
    $check = Join-Path $env:TEMP ('Upkeep_tgcheck_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    try {
        $p = Start-Process -FilePath $Executable -ArgumentList @('--config', "`"$ConfigPath`"", '--dry-run', '--only', 'rustup') `
            -PassThru -WindowStyle Hidden -RedirectStandardOutput "$check.out" -RedirectStandardError "$check.err" -ErrorAction Stop
        if (-not $p.WaitForExit(60000)) { & taskkill.exe /T /F /PID $p.Id 2>&1 | Out-Null }
        $said = (Get-Content -LiteralPath "$check.out", "$check.err" -Raw -ErrorAction SilentlyContinue) -join "`n"
        if ($said -match 'Failed to deserialize|TOML parse error') {
            $why = ($said -split "`r?`n" | Where-Object { $_ -match 'unknown field' } | Select-Object -First 1)
            if (-not $why) { $why = ($said -split "`r?`n" | Where-Object { $_ -match 'TOML parse error' } | Select-Object -First 1) }
            $why = (($why -replace '\x1b\[[0-9;]*m', '') -replace ', expected one of.*$', '').Trim()
            $msg = "[topgrade] Not run: this topgrade version can't read the settings Upkeep gives it ($why). Running it anyway would repeat steps Upkeep does itself. Update Upkeep to fix this."
            Write-Host $msg
            if ($LogFile) { try { Add-Content -LiteralPath $LogFile -Value $msg -Encoding UTF8 } catch {} }
            exit 1
        }
    } catch {
        # The check itself could not run; topgrade's own run reports the problem.
    } finally {
        Remove-Item -LiteralPath "$check.out", "$check.err" -Force -ErrorAction SilentlyContinue
    }
}

$arguments = '--config "' + $ConfigPath + '"'
if ($ExtraArguments) { $arguments = "$arguments $ExtraArguments" }
$code = Invoke-StreamedProcess -FilePath $Executable -Arguments $arguments -Tag 'topgrade' `
    -LogFile $LogFile -TimeoutSec ($TimeoutMin * 60) -HeartbeatSec $HeartbeatSec `
    -CollapsePattern '^\W*(\S+) has no GitHub metadata\. Run' `
    -CollapseText "[topgrade] {0} skill(s) record no GitHub source, so gh does not update them; Upkeep's agent skills step looks after those that have another source."
exit $code
