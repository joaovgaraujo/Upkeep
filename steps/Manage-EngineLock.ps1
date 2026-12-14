# The owner is the calling cmd.exe, not this short-lived PowerShell helper.
# Serialize inspection + replacement; never expire a lock by elapsed time.
[CmdletBinding()]
param([ValidateSet('Acquire', 'Release')][string]$Action = 'Acquire',
      [string]$LockDirectory = (Join-Path $env:TEMP 'SystemUpdate_Topgrade.lock'))

function Invoke-EngineLock {
    param([string]$Action, [string]$LockDirectory, $Caller)
    $ownerFile = Join-Path $LockDirectory 'owner.json'
    $identity = [pscustomobject]@{
        ProcessId = [int]$Caller.ProcessId
        Created = $Caller.CreationDate.ToUniversalTime().Ticks.ToString()
    }
    $saved = $null
    if (Test-Path -LiteralPath $ownerFile) {
        try { $saved = Get-Content -LiteralPath $ownerFile -Raw | ConvertFrom-Json }
        catch { } # Interrupted write: use the live engine scan below.
    }
    if ($Action -eq 'Release') {
        if ($saved -and $saved.ProcessId -eq $identity.ProcessId -and $saved.Created -eq $identity.Created) {
            Remove-Item -LiteralPath $ownerFile -Force -ErrorAction Stop
            # No recursive deletion: retain unexpected contents for inspection.
            if (@(Get-ChildItem -LiteralPath $LockDirectory -Force).Count -eq 0) {
                Remove-Item -LiteralPath $LockDirectory -Force -ErrorAction Stop
            }
        }
        return 0
    }
    if ($saved -and $saved.ProcessId -and $saved.Created) {
        $owner = Get-CimInstance Win32_Process -Filter "ProcessId = $([int]$saved.ProcessId)" -ErrorAction Stop
        if ($owner -and $owner.CreationDate.ToUniversalTime().Ticks.ToString() -eq $saved.Created) {
            Write-Host "[guard] An update is still running (PID $($saved.ProcessId)). Wait for it to finish or stop it in its Upkeep window."
            return 2
        }
    }
    # Also protects runs from older versions, which never recorded an owner.
    # Scan even when the old folder is absent (another account has another TEMP).
    $engines = @(Get-CimInstance Win32_Process -Filter "Name = 'cmd.exe'" -ErrorAction Stop |
        Where-Object { $_.ProcessId -ne $Caller.ProcessId -and "$($_.ProcessId)" -notin ("$env:UPKEEP_RELAY_PID" -split ',') -and $_.CommandLine -match '(?i)SystemUpdate_Topgrade\.bat' })
    # UPKEEP_RELAY_PID (comma-separated): the engine started over SSH that
    # handed this run to the desktop session (steps\Invoke-InDesktop.ps1) and
    # is only waiting for it; it is not a second engine.
    if ($engines.Count -gt 0) {
        Write-Host "[guard] Another update engine is running (PID $($engines[0].ProcessId)). Wait for it to finish or stop it in its Upkeep window."
        return 2
    }
    if (Test-Path -LiteralPath $LockDirectory) {
        Write-Host '[guard] Recovered an abandoned update lock. Starting normally.'
    } else {
        New-Item -ItemType Directory -Path $LockDirectory -ErrorAction Stop | Out-Null
    }
    $identity | ConvertTo-Json | Set-Content -LiteralPath $ownerFile -Encoding UTF8 -ErrorAction Stop
    return 0
}

# Windows can cancel a process query while it is busy ("Call cancelled",
# 2026-12-09: two starts refused in 16 seconds, the next one worked). Asking
# again is safe; without an answer the update still does not start.
function Invoke-WithCimRetry {
    param([scriptblock]$Script, [int]$Attempts = 5, [int]$DelayMs = 3000)
    for ($i = 1; ; $i++) {
        try { return (& $Script) }
        catch [Microsoft.Management.Infrastructure.CimException] {
            if ($i -ge $Attempts) { throw "Windows did not answer which programs are running ($("$($_.Exception.Message)".Trim())). Try again in a few minutes, or restart the PC." }
            Start-Sleep -Milliseconds $DelayMs
        }
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    $ErrorActionPreference = 'Stop'
    $mutex = $null
    $held = $false
    $code = 1
    try {
        $mutex = New-Object System.Threading.Mutex($false, 'Global\Upkeep.EngineLock.Management')
        try { $held = $mutex.WaitOne(30000) }
        catch [System.Threading.AbandonedMutexException] { $held = $true }
        if (-not $held) { throw 'Timed out checking update ownership. Try again shortly.' }
        $code = Invoke-WithCimRetry {
            $helper = Get-CimInstance Win32_Process -Filter "ProcessId = $PID" -ErrorAction Stop
            $caller = Get-CimInstance Win32_Process -Filter "ProcessId = $($helper.ParentProcessId)" -ErrorAction Stop
            if (-not $caller -or $caller.Name -ne 'cmd.exe') { throw 'The lock helper must be called by the batch engine.' }
            Invoke-EngineLock -Action $Action -LockDirectory $LockDirectory -Caller $caller
        }
    } catch {
        Write-Host "[guard] Could not $($Action.ToLower()) the update lock: $($_.Exception.Message)"
    } finally {
        if ($held) { $mutex.ReleaseMutex() }
        if ($mutex) { $mutex.Dispose() }
    }
    exit $code
}
