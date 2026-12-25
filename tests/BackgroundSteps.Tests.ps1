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
    It 'starts next to topgrade only when Hold allows it, and otherwise after it' {
        $allowed = $bat.IndexOf('if exist "%TGDIR%\background-ok.txt" (')
        $topgrade = $bat.IndexOf('steps\Invoke-Topgrade.ps1" -ConfigPath')
        $allowed | Should -BeGreaterThan 0
        $topgrade | Should -BeGreaterThan $allowed
        foreach ($s in @(@('SKILLS', 'start_skills'), @('WU', 'start_winupdate'))) {
            $bat.IndexOf("if `"%$($s[0])_STATUS%`"==`"skipped`" call :$($s[1])") | Should -BeGreaterThan $topgrade
            $bat | Should -Match "(?m)^:$($s[1])\r?$"
        }
    }
    It 'is joined before the summary, and Windows Update before the feature update' {
        $wu = $bat.IndexOf('-PidFile "%WU_PIDFILE%" -LogFile "%LOGFILE%" -Tag winupdate')
        $feature = $bat.IndexOf('steps\Invoke-FeatureUpdate.ps1" -LogFile')
        $join = $bat.IndexOf('-PidFile "%SKILLS_PIDFILE%" -LogFile "%LOGFILE%" -Tag skills')
        $summary = $bat.IndexOf('echo   Agent skills    : %SKILLS_STATUS%')
        $wu | Should -BeGreaterThan 0
        $feature | Should -BeGreaterThan $wu
        $join | Should -BeGreaterThan $feature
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

Describe 'When Hold allows steps next to topgrade' {
    BeforeAll {
        $ast = [Management.Automation.Language.Parser]::ParseFile("$repoRoot\steps\Protect-InUsePackages.ps1", [ref]$null, [ref]$null)
        $fn = $ast.Find({ $args[0] -is [Management.Automation.Language.FunctionDefinitionAst] -and $args[0].Name -eq 'Save-BackgroundOk' }, $true)
        . ([scriptblock]::Create($fn.Extent.Text))
        $savedLocal = $env:LOCALAPPDATA
        function Test-Allowed {
            param([string[]]$Disabled, [string]$Quick = '--disable rustup github_cli_skills')
            $env:LOCALAPPDATA = Join-Path $TestDrive ([guid]::NewGuid().ToString())
            New-Item "$env:LOCALAPPDATA\SystemUpdate" -ItemType Directory -Force | Out-Null
            Set-Content "$env:LOCALAPPDATA\SystemUpdate\topgrade-quick-args.txt" $Quick
            $hasChoco = $true
            $backgroundPath = "$env:LOCALAPPDATA\SystemUpdate\background-ok.txt"
            $tgDisable = New-Object System.Collections.Generic.List[string]
            $Disabled | ForEach-Object { $tgDisable.Add($_) }
            Save-BackgroundOk
            Test-Path $backgroundPath
        }
    }
    BeforeEach { Mock Get-Command { $true } }
    AfterAll { $env:LOCALAPPDATA = $savedLocal }
    It 'allows them when no step left can use Windows Installer' {
        Test-Allowed 'chocolatey', 'tailscale', 'wsl_update' | Should -BeTrue
    }
    It 'refuses while Chocolatey, tailscale or wsl_update will run' {
        Test-Allowed 'tailscale', 'wsl_update' | Should -BeFalse
        Test-Allowed 'chocolatey', 'wsl_update' | Should -BeFalse
        Test-Allowed 'chocolatey', 'tailscale' | Should -BeFalse
    }
    It 'refuses while gh''s skills step is still to come' {
        Test-Allowed 'chocolatey', 'tailscale', 'wsl_update' -Quick '--disable rustup' | Should -BeFalse
    }
}

Describe 'JDownloader''s bounded update pass (a fake java.exe)' {
    BeforeAll {
        $jd = Join-Path $TestDrive 'JD'
        New-Item "$jd\jre\bin", "$jd\logs\updatehistory" -ItemType Directory -Force | Out-Null
        Set-Content "$jd\JDownloader.jar" ''
        Set-Content "$TestDrive\java.cs" @'
using System; using System.IO; using System.Threading;
class P { static void Main() {
    Console.Error.WriteLine("Launchstate: LAUNCHING_JD");
    if (!File.Exists("silent")) Console.Error.WriteLine("Initialisation finished");
    Thread.Sleep(60000); } }
'@
        & "$env:SystemRoot\Microsoft.NET\Framework64\v4.0.30319\csc.exe" /nologo "/out:$jd\jre\bin\java.exe" "$TestDrive\java.cs" | Out-Null
        function Invoke-JD {
            $watch = [Diagnostics.Stopwatch]::StartNew()
            $out = & $windowsPowerShell -NoProfile -ExecutionPolicy Bypass -File "$repoRoot\steps\Update-JDownloader.ps1" -JDownloaderPath $jd -TimeoutSec 12 -SettleSec 2 | Out-String
            [pscustomobject]@{ Output = $out; Seconds = $watch.Elapsed.TotalSeconds }
        }
    }
    BeforeEach { if (Get-Process JDownloader2 -ErrorAction SilentlyContinue) { Set-ItResult -Skipped -Because 'JDownloader is open' } }
    It 'ends soon after JDownloader reports its startup check is over' {
        $r = Invoke-JD
        $r.Output | Should -Match 'Update check finished'
        $r.Seconds | Should -BeLessThan 11
    }
    It 'keeps the full bound when that line never comes' {
        Set-Content "$jd\silent" ''
        (Invoke-JD).Output | Should -Match 'Bounded window elapsed'
    }
}
