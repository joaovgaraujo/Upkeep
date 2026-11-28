BeforeAll {
    $repo = Split-Path $PSScriptRoot -Parent
    $bat = Get-Content "$repo\SystemUpdate_Topgrade.bat" -Raw
    $start = $bat.IndexOf('rem -- Ensure topgrade is installed')
    $end = $bat.IndexOf('rem -- Ensure PSWindowsUpdate is installed')
    $preflight = $bat.Substring($start, $end - $start)
}
# A fresh PC without administrator rights cannot run topgrade (its Visual C++
# runtime needs an admin), and the whole no-admin run used to stop there.
Describe 'A missing or broken topgrade skips only the topgrade step' {
    It 'never exits the engine from the topgrade preflight' {
        $preflight | Should -Not -Match 'exit /b'
    }
    It 'checks that topgrade starts, not only that it is on PATH' {
        $preflight | Should -Match 'topgrade --version >nul 2>&1'
        $preflight | Should -Match 'set "TG_OK=0"'
        $preflight | Should -Match 'set "UPKEEP_NO_TOPGRADE=1"'
    }
    It 'installs without dependencies in user mode' {
        $preflight | Should -Match 'WG_SCOPE=--scope user --skip-dependencies'
    }
    It 'gates the topgrade run and reports it as skipped' {
        $bat | Should -Match 'if "%TG_OK%"=="1" if not "%DASHBOARD_SKIP_APPS%"=="1" if not "%DASHBOARD_SKIP_OTHER_APPS%"=="1" \('
        $bat | Should -Match 'if "%TG_OK%"=="0" set "RC=0"'
        $bat | Should -Match 'TOPGRADE_STATUS=skipped - topgrade unavailable'
    }
    It 'keeps the quick topgrade steps out of the winget run' {
        Get-Content "$repo\steps\Update-WingetApps.ps1" -Raw | Should -Match "UPKEEP_NO_TOPGRADE -eq '1'"
    }
}

Describe 'Early exits reach the caller' {
    It 'has no exit code set inside a parenthesized block' {
        # Indented = inside a block; cmd /c can report those as 0.
        $bat | Should -Not -Match '(?m)^[ \t]+exit /b [^\r\n]'
        $bat | Should -Match '(?m)^:abort_exit\r?\nexit /b %ABORT_RC%'
    }
    It 'returns the abort code through cmd /c from nested blocks' {
        $f = Join-Path $TestDrive 'abort.bat'
        $tail = [regex]::Match($bat, '(?m)^:abort_exit\r?\nexit /b %ABORT_RC%').Value
        Set-Content $f ("@echo off`r`nsetlocal EnableDelayedExpansion`r`nwhere nothere1 >nul 2>&1`r`nif %errorLevel% neq 0 (`r`n  cmd /c exit 5`r`n  if !errorLevel! neq 0 (`r`n    where nothere2 >nul 2>&1`r`n    if !errorLevel! neq 0 (`r`n      if `"%INTERACTIVE%`"==`"1`" pause`r`n      (set `"ABORT_RC=7`" & goto :abort_exit)`r`n    )`r`n  )`r`n)`r`nexit /b 0`r`n" + ($tail -replace "\r?\n", "`r`n")) -Encoding ASCII
        & cmd.exe /c "`"$f`"" 2>&1 | Out-Null
        $LASTEXITCODE | Should -Be 7
    }
}

Describe 'Client results survive a failed cleanup' {
    It 'cannot throw while removing its temp folder' {
        Get-Content "$repo\steps\Invoke-ClientUpdates.ps1" -Raw |
            Should -Match 'Remove-Item -LiteralPath \$resolved -Recurse -Force -ErrorAction SilentlyContinue'
    }
}
