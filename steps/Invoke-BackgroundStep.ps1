<#
.SYNOPSIS
    Runs one step script and records its PID and exit code, so the engine can
    start it with `start /b` and join it later.

.DESCRIPTION
    cmd gets neither a handle nor an exit code from `start /b`. This writes
    "<pid> <start time>" to -PidFile at once (steps\Wait-BackgroundStep.ps1
    waits on it) and the step's exit code to -ResultFile when it ends. The step
    writes its own output and stays in the engine's process tree, so Stop in
    the dashboard ends it too.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Script,
    [Parameter(Mandatory)][string]$PidFile,
    [Parameter(Mandatory)][string]$ResultFile,
    [string]$LogFile
)
$self = Get-Process -Id $PID
"$PID $($self.StartTime.ToString('o'))" | Set-Content -LiteralPath $PidFile -Encoding ASCII
$code = 1
try {
    & "$PSHOME\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot $Script) -LogFile $LogFile
    $code = $LASTEXITCODE
} finally {
    Set-Content -LiteralPath $ResultFile -Value $code -Encoding ASCII
}
exit $code
