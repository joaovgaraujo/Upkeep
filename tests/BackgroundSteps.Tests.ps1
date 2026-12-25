BeforeAll {
    $repoRoot = Split-Path $PSScriptRoot -Parent
    $windowsPowerShell = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
    $bat = Get-Content "$repoRoot\SystemUpdate_Topgrade.bat" -Raw
}

Describe 'A step run in the background and joined later' {
    BeforeEach {
        $case = Join-Path $TestDrive ([guid]::NewGuid().ToString())
        New-Item $case -ItemType Directory | Out-Null
        Copy-Item "$repoRoot\steps\Invoke-BackgroundStep.ps1", "$repoRoot\steps\Wait-BackgroundStep.ps1", "$repoRoot\steps\Stream-Process.ps1" $case
        Set-Content "$case\Fake.ps1" 'param($LogFile) Start-Sleep -Seconds 3; Add-Content $LogFile "step ran"; exit 3'
    }
    It 'waits for the step and hands over its exit code' {
        $null = Start-Process $windowsPowerShell -WindowStyle Hidden -PassThru -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$case\Invoke-BackgroundStep.ps1`" -Script Fake.ps1 -PidFile `"$case\pid`" -ResultFile `"$case\rc`" -LogFile `"$case\log`""
        & $windowsPowerShell -NoProfile -ExecutionPolicy Bypass -File "$case\Wait-BackgroundStep.ps1" -PidFile "$case\pid" -StartGraceSec 30 -What 'fixture' | Out-Null
        $LASTEXITCODE | Should -Be 0
        (Get-Content "$case\rc" -TotalCount 1).Trim() | Should -Be '3'
        Get-Content "$case\log" -Raw | Should -Match 'step ran'
    }
    It 'is joined in the engine before the summary, after Windows Update' {
        $start = $bat.IndexOf('Invoke-BackgroundStep.ps1" -Script Update-AgentSkills.ps1')
        $wu = $bat.IndexOf('steps\Invoke-WindowsUpdate.ps1" -LogFile')
        $join = $bat.IndexOf('-PidFile "%SKILLS_PIDFILE%" -LogFile "%LOGFILE%" -Tag skills')
        $summary = $bat.IndexOf('echo   Agent skills    : %SKILLS_STATUS%')
        $start | Should -BeGreaterThan 0
        $wu | Should -BeGreaterThan $start
        $join | Should -BeGreaterThan $wu
        $summary | Should -BeGreaterThan $join
    }
    It 'leaves the skills CLI to the skills step' {
        @([regex]::Matches($bat, 'echo disable = \[[^\]]*"skills"')).Count | Should -Be 2
    }
}

Describe 'Store updates held by an app''s own service' {
    BeforeAll {
        $ast = [Management.Automation.Language.Parser]::ParseFile("$repoRoot\steps\Update-StoreApps.ps1", [ref]$null, [ref]$null)
        $fn = $ast.Find({ $args[0] -is [Management.Automation.Language.FunctionDefinitionAst] -and $args[0].Name -eq 'Get-ServicesHoldingPackage' }, $true)
        . ([scriptblock]::Create($fn.Extent.Text))
        $dir = 'C:\Program Files\WindowsApps\Fixture.App_1.0_x64__abc'
    }
    BeforeEach {
        Mock Get-CimInstance { @([pscustomobject]@{ Name = 'FixtureSvc'; ProcessId = 10; PathName = "`"$dir\svc.exe`"" }, [pscustomobject]@{ Name = 'Other'; ProcessId = 99; PathName = 'C:\other.exe' }) }
    }
    It 'names the service when only the service runs' {
        Mock Get-Process { @([pscustomobject]@{ Id = 10; Path = "$dir\svc.exe" }, [pscustomobject]@{ Id = 99; Path = 'C:\other.exe' }) }
        @(Get-ServicesHoldingPackage -FamilyName 'Fixture.App_abc') | Should -Be @('FixtureSvc')
    }
    It 'names nothing while the app itself is open' {
        Mock Get-Process { @([pscustomobject]@{ Id = 10; Path = "$dir\svc.exe" }, [pscustomobject]@{ Id = 11; Path = "$dir\app.exe" }) }
        @(Get-ServicesHoldingPackage -FamilyName 'Fixture.App_abc').Count | Should -Be 0
    }
}
