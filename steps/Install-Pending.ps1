<#
.SYNOPSIS
    Runs at Windows start as SYSTEM: installs the updates steps\Pending.ps1 set
    aside because a program was using the app. Runs from a copy in Program
    Files\Upkeep\Pending, next to the installers.

.DESCRIPTION
    An app that was updated or removed in the meantime is dropped: its
    installer would otherwise put an older version back. An installer that
    fails is tried at three starts, then dropped; the next Upkeep run looks at
    the app again. When nothing is left the task removes itself.
    What happened is written to last.log, which the next run prints.
#>
[CmdletBinding()]
param(
    [string]$Root = $PSScriptRoot,
    [string]$TaskName = 'Upkeep Pending Installs',
    [int]$TimeoutMin = 15
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$log = Join-Path $Root 'last.log'
function Write-Result { param([string]$Line) Add-Content -LiteralPath $log -Value "$(Get-Date -Format 'yyyy-MM-dd HH:mm') $Line" -Encoding UTF8 }

$left = 0
foreach ($dir in @(Get-ChildItem -LiteralPath $Root -Directory)) {
    $jobPath = Join-Path $dir.FullName 'job.json'
    $drop = $true
    $label = $dir.Name
    try {
        $job = Get-Content -LiteralPath $jobPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $label = "$($job.Name) $($job.Available)"
        $file = Join-Path $dir.FullName $job.File
        $now = "$((Get-ItemProperty -LiteralPath $job.App -ErrorAction SilentlyContinue).DisplayVersion)"
        if ($now -ne $job.Current) {
            Write-Result "$($label): not needed any more (installed: $(if ($now) { $now } else { 'none' }))."
        } elseif ((Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash -ne $job.Sha256) {
            Write-Result "$($label): the saved installer has changed, so it was not run."
        } else {
            # Counted first: a start that is cut short must not repeat forever.
            $job.Tries = [int]$job.Tries + 1
            $job | ConvertTo-Json | Set-Content -LiteralPath $jobPath -Encoding UTF8
            $exe = $file; $arguments = $job.Arguments
            if ($job.Type -in 'msi', 'wix') { $exe = "$env:SystemRoot\System32\msiexec.exe"; $arguments = "/i `"$file`" $arguments" }
            $p = Start-Process -FilePath $exe -ArgumentList $arguments -WindowStyle Hidden -PassThru
            $null = $p.Handle
            if (-not $p.WaitForExit($TimeoutMin * 60000)) {
                & "$env:SystemRoot\System32\taskkill.exe" /T /F /PID $p.Id 2>&1 | Out-Null
                $why = "did not finish in $TimeoutMin minutes"
            } else { $why = "exit code $($p.ExitCode)" }
            if ($p.HasExited -and $p.ExitCode -in 0, 3010, 1641) {
                Write-Result "$($label): installed when Windows started."
            } else {
                $drop = $job.Tries -ge 3
                Write-Result "$($label): could not be installed when Windows started ($why). $(if ($drop) { 'Given up.' } else { 'Tried again at the next start.' })"
            }
        }
    } catch { Write-Result "$($label): $($_.Exception.Message)" }
    if ($drop) { Remove-Item -LiteralPath $dir.FullName -Recurse -Force -ErrorAction SilentlyContinue } else { $left++ }
}
if (-not $left) { Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue }
exit 0
