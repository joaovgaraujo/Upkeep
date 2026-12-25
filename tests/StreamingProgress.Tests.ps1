BeforeAll {
    $repoRoot = Split-Path $PSScriptRoot -Parent
    $windowsPowerShell = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"

    # Starts a step script in Windows PowerShell 5.1 (what the bat uses) and
    # returns the process, so a test can inspect the log WHILE it runs.
    function Start-Step {
        param([string]$Script, [string[]]$Arguments)
        $argLine = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$Script`"") + $Arguments
        $proc = Start-Process -FilePath $windowsPowerShell -ArgumentList $argLine -PassThru -WindowStyle Hidden `
            -RedirectStandardOutput (Join-Path $TestDrive ([guid]::NewGuid().ToString() + '.out'))
        # Windows PowerShell 5.1 (what CI runs Pester under) only reports
        # .ExitCode if the handle was acquired while the process was alive.
        $null = $proc.Handle
        $proc
    }

    function Wait-ForText {
        param([string]$Path, [string]$Pattern, [int]$TimeoutSec = 20)
        $deadline = (Get-Date).AddSeconds($TimeoutSec)
        while ((Get-Date) -lt $deadline) {
            if ((Test-Path $Path) -and ((Get-Content $Path -Raw -ErrorAction SilentlyContinue) -match $Pattern)) { return $true }
            Start-Sleep -Milliseconds 100
        }
        $false
    }
}

Describe 'topgrade output streams as it is produced' {
    BeforeAll {
        # A fake topgrade: one line, a silent stretch, another line, exit 7.
        # The silence is 5x the heartbeat: on a slow runner the step can read
        # 'first line' seconds late, and the heartbeat counts from that read.
        $fake = Join-Path $TestDrive 'fake-topgrade.cmd'
        Set-Content $fake -Encoding Ascii -Value @(
            '@echo first line'
            '@powershell -NoProfile -Command "Start-Sleep -Seconds 10"'
            '@echo second line'
            '@exit /b 7'
        )
    }
    It 'logs early output before the program finishes and keeps its exit code' {
        $log = Join-Path $TestDrive 'topgrade.log'
        $proc = Start-Step "$repoRoot\steps\Invoke-Topgrade.ps1" @('-ConfigPath', 'unused.toml', '-LogFile', "`"$log`"", '-Executable', "`"$fake`"", '-HeartbeatSec', '2')
        Wait-ForText $log 'first line' | Should -BeTrue
        (Get-Content $log -Raw) | Should -Not -Match 'second line'
        $proc.WaitForExit(30000) | Should -BeTrue
        $proc.ExitCode | Should -Be 7
        $text = Get-Content $log -Raw
        $text | Should -Match '\[topgrade\] still running'
        $text | Should -Match 'second line'
        $text | Should -Match '\[topgrade\] finished in .* \(exit 7\)'
    }
    It 'does not wait long on a leftover child that keeps the output open' {
        . "$repoRoot\steps\Stream-Process.ps1"
        $leaves = Join-Path $TestDrive 'leaves.cmd'
        Set-Content $leaves -Encoding Ascii -Value '@echo done', '@start /b ping -n 25 127.0.0.1 >nul 2>nul', '@start /b powershell -NoProfile -Command "Start-Sleep -Seconds 25"', '@exit /b 0'
        $log = Join-Path $TestDrive 'leaves.log'
        $watch = [Diagnostics.Stopwatch]::StartNew()
        Invoke-StreamedProcess -FilePath $leaves -Tag 'fixture' -LogFile $log 6>$null | Should -Be 0
        $watch.Elapsed.TotalSeconds | Should -BeLessThan 9
        Get-Content $log -Raw | Should -Match 'done'
    }
    It 'kills a hung program at the timeout and reports it' {
        . "$repoRoot\steps\Stream-Process.ps1"
        $hung = Join-Path $TestDrive 'hung.cmd'
        Set-Content $hung -Encoding Ascii -Value '@powershell -NoProfile -Command "Start-Sleep -Seconds 60"'
        $log = Join-Path $TestDrive 'timeout.log'
        $code = Invoke-StreamedProcess -FilePath $hung -Tag 'fixture' -LogFile $log -TimeoutSec 2 -HeartbeatSec 60 6>$null
        $code | Should -Be 1
        Get-Content $log -Raw | Should -Match '\[timeout\] fixture exceeded'
    }
    It 'reports a program that cannot be started instead of throwing' {
        . "$repoRoot\steps\Stream-Process.ps1"
        $log = Join-Path $TestDrive 'missing.log'
        Invoke-StreamedProcess -FilePath (Join-Path $TestDrive 'no-such-program.exe') -Tag 'fixture' -LogFile $log 6>$null | Should -Be 1
        Get-Content $log -Raw | Should -Match '\[error\] Could not start'
    }
}

Describe 'Windows Update progress streams from the job' {
    It 'shows job output while the job is still running' {
        $log = Join-Path $TestDrive 'wu.log'
        $runner = Join-Path $TestDrive 'wu-runner.ps1'
        Set-Content $runner -Value @"
& '$repoRoot\steps\Invoke-WindowsUpdate.ps1' -LogFile '$log' -HeartbeatSec 2 -JobBody { 'Downloading KB0000001'; Start-Sleep -Seconds 10; 'Installed KB0000001' }
exit `$LASTEXITCODE
"@
        $proc = Start-Step $runner @()
        Wait-ForText $log 'Downloading KB0000001' | Should -BeTrue
        (Get-Content $log -Raw) | Should -Not -Match 'Installed KB0000001'
        $proc.WaitForExit(30000) | Should -BeTrue
        $proc.ExitCode | Should -Be 0
        $text = Get-Content $log -Raw
        $text | Should -Match '\[winupdate\] still running'
        $text | Should -Match 'Installed KB0000001'
        $text | Should -Match '\[winupdate\] finished in .* \(ok\)'
    }
    It 'reports a failed job with its error and exit 1' {
        $log = Join-Path $TestDrive 'wu-fail.log'
        $runner = Join-Path $TestDrive 'wu-fail.ps1'
        Set-Content $runner -Value @"
& '$repoRoot\steps\Invoke-WindowsUpdate.ps1' -LogFile '$log' -JobBody { throw 'fixture module missing' }
exit `$LASTEXITCODE
"@
        $proc = Start-Step $runner @()
        $proc.WaitForExit(30000) | Should -BeTrue
        $proc.ExitCode | Should -Be 1
        $text = Get-Content $log -Raw
        $text | Should -Match '\[error\] fixture module missing'
        $text | Should -Match '\(error\)'
    }
    It 'retries a failed pass once and reports ok when the retry succeeds' {
        $log = Join-Path $TestDrive 'wu-retry.log'
        $marker = Join-Path $TestDrive 'wu-first-pass-ran'
        $runner = Join-Path $TestDrive 'wu-retry.ps1'
        # The marker file is how the second pass knows it is the second one:
        # each pass is a fresh job process.
        Set-Content $runner -Value @"
& '$repoRoot\steps\Invoke-WindowsUpdate.ps1' -LogFile '$log' -JobBody {
    if (-not (Test-Path '$marker')) { New-Item '$marker' | Out-Null; throw 'Exception from HRESULT: 0x80248007' }
    'Installed KB0000002'
}
exit `$LASTEXITCODE
"@
        $proc = Start-Step $runner @()
        $proc.WaitForExit(30000) | Should -BeTrue
        $proc.ExitCode | Should -Be 0
        $text = Get-Content $log -Raw
        $text | Should -Match '\[warn\] Exception from HRESULT: 0x80248007'
        $text | Should -Match 'retry 1 of 1'
        $text | Should -Match 'Installed KB0000002'
        $text | Should -Not -Match '\[error\]'
        $text | Should -Match '\[winupdate\] finished in .* \(ok\)'
    }
}

Describe 'Client worker output streams while the worker runs' {
    BeforeEach {
        $savedSkip = @{}
        foreach ($key in @('DASHBOARD_SKIP_APPS','DASHBOARD_SKIP_STORE','DASHBOARD_SKIP_STEAM','DASHBOARD_SKIP_OTHER_APPS')) {
            $savedSkip[$key] = [Environment]::GetEnvironmentVariable($key)
            [Environment]::SetEnvironmentVariable($key, $null)
        }
    }
    AfterEach {
        foreach ($key in $savedSkip.Keys) { [Environment]::SetEnvironmentVariable($key, $savedSkip[$key]) }
    }
    It 'forwards a long worker''s early lines before it exits, once each' {
        $case = Join-Path $TestDrive 'clients'
        New-Item $case -ItemType Directory | Out-Null
        Copy-Item "$repoRoot\steps\Invoke-ClientUpdates.ps1", "$repoRoot\steps\Stream-Process.ps1" $case
        Set-Content "$case\Update-StoreApps.ps1" "Write-Output '[store] early progress'; Start-Sleep -Seconds 10; Write-Output '[store] late progress'; exit 0"
        Set-Content "$case\Update-JDownloader.ps1" 'exit 2'
        Set-Content "$case\Update-SteamGames.ps1" 'exit 2'
        Set-Content "$case\Update-GHub.ps1" 'exit 2'
        Set-Content "$case\Update-RustDesk.ps1" 'exit 2'
        $log = Join-Path $case 'run.log'
        $proc = Start-Step "$case\Invoke-ClientUpdates.ps1" @('-ResultFile', "`"$case\result.txt`"", '-LogFile', "`"$log`"", '-HeartbeatSec', '2')
        Wait-ForText $log '\[store\] early progress' | Should -BeTrue
        (Get-Content $log -Raw) | Should -Not -Match 'late progress'
        $proc.WaitForExit(30000) | Should -BeTrue
        $proc.ExitCode | Should -Be 0
        $text = Get-Content $log -Raw
        ([regex]::Matches($text, 'early progress')).Count | Should -Be 1
        ([regex]::Matches($text, 'late progress')).Count | Should -Be 1
        $text | Should -Match '\[store\] still running'
        $text | Should -Match '\[clients\] STORE: ok \(after'
    }
}

Describe 'topgrade questions nobody can answer' {
    It 'turns off the breaking-changes question, in the config check too' {
        # topgrade 18 asked "Continue?" in a hidden window until its time limit.
        $fake = Join-Path $TestDrive 'asking-topgrade.cmd'
        $seen = Join-Path $TestDrive 'seen.txt'
        Set-Content $fake -Encoding Ascii -Value "@echo [%TOPGRADE_SKIP_BRKC_NOTIFY%]>> `"$seen`""
        $conf = Join-Path $TestDrive 'ask.toml'; Set-Content $conf '[misc]'
        $proc = Start-Step "$repoRoot\steps\Invoke-Topgrade.ps1" @('-ConfigPath', "`"$conf`"", '-Executable', "`"$fake`"")
        $proc.WaitForExit(60000) | Should -BeTrue
        @(Get-Content $seen) | Should -Be @('[true]', '[true]')
    }
    It 'ends topgrade itself, not only its wrapper, when the quick steps run too long' {
        $ast = [Management.Automation.Language.Parser]::ParseFile("$repoRoot\steps\Update-WingetApps.ps1", [ref]$null, [ref]$null)
        $fn = $ast.Find({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Complete-QuickTopgrade' }, $true).Extent.Text
        . ([scriptblock]::Create($fn.Replace('AddMinutes(17)', 'AddSeconds(-1)')))
        function Write-StepOutput { }
        $kidPid = Join-Path $TestDrive 'quick-kid.pid'
        $wrapper = Join-Path $TestDrive 'quick-wrapper.ps1'
        Set-Content $wrapper -Encoding Ascii -Value "`$k = Start-Process ping.exe -ArgumentList '-n 60 127.0.0.1' -WindowStyle Hidden -PassThru; `$k.Id | Set-Content '$kidPid'; `$k.WaitForExit()"
        $p = Start-Process $windowsPowerShell -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$wrapper`"" -WindowStyle Hidden -PassThru
        $null = $p.Handle
        Wait-ForText $kidPid '\d' | Should -BeTrue
        $kid = [int](Get-Content $kidPid)
        $script:quick = @([pscustomobject]@{ Process = $p; Out = (Join-Path $TestDrive 'quick.txt'); Steps = @('miktex') })
        $local = $env:LOCALAPPDATA
        try {
            $env:LOCALAPPDATA = "$TestDrive"
            Complete-QuickTopgrade
        } finally { $env:LOCALAPPDATA = $local }
        Start-Sleep -Milliseconds 500
        $left = Get-Process -Id $kid -ErrorAction SilentlyContinue
        if ($left) { Stop-Process -Id $kid -Force }
        $left | Should -BeNullOrEmpty
    }
}

Describe 'topgrade settings it cannot read' {
    It 'does not run topgrade when it rejects the config' {
        # A fake topgrade that rejects the config, as topgrade 18 did with no_retry.
        $fake = Join-Path $TestDrive 'strict-topgrade.cmd'
        $ran = Join-Path $TestDrive 'ran.txt'
        Set-Content $fake -Encoding Ascii -Value @(
            '@echo off'
            'echo %* | findstr /c:"--dry-run" >nul && (echo ERROR Failed to deserialize x.toml: TOML parse error at line 6, column 1 & echo unknown field `no_retry`, expected one of `ask_retry` & exit /b 0)'
            "echo ran > `"$ran`""
        )
        $conf = Join-Path $TestDrive 'tg.toml'; Set-Content $conf "[misc]`nno_retry = true"
        $log = Join-Path $TestDrive 'strict.log'
        $proc = Start-Step "$repoRoot\steps\Invoke-Topgrade.ps1" @('-ConfigPath', "`"$conf`"", '-LogFile', "`"$log`"", '-Executable', "`"$fake`"")
        $proc.WaitForExit(60000) | Should -BeTrue
        $proc.ExitCode | Should -Be 1
        Test-Path $ran | Should -BeFalse
        Get-Content $log -Raw | Should -Match "Not run: .*unknown field ``no_retry``"
    }
    It 'writes only settings topgrade 17 and 18 both read' {
        $bat = Get-Content "$repoRoot\SystemUpdate_Topgrade.bat" -Raw
        $bat | Should -Not -Match 'echo (no_retry|skip_notify|no_self_update)'
        $bat | Should -Match 'echo ask_retry = false'
    }
}
