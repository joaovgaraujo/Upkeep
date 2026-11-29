BeforeAll {
    $repo = Split-Path $PSScriptRoot -Parent
    $ps51 = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    . "$repo\steps\Nvidia-Helpers.ps1"
    # Only the functions: the script itself has mandatory parameters and acts.
    $ast = [Management.Automation.Language.Parser]::ParseFile("$repo\steps\Update-Upkeep.ps1", [ref]$null, [ref]$null)
    foreach ($f in $ast.FindAll({ $args[0] -is [Management.Automation.Language.FunctionDefinitionAst] }, $false)) {
        if ($f.Name -ne 'Write-Log') { . ([scriptblock]::Create($f.Extent.Text)) }
    }
}

Describe 'NVIDIA card detection' {
    It 'finds a card that has no driver yet' {
        $basic = [pscustomobject]@{ Name = 'Microsoft Basic Display Adapter'; PNPDeviceID = 'PCI\VEN_10DE&DEV_2684&SUBSYS_40BF1458&REV_A1\4&1'; DriverVersion = '10.0.26100.1' }
        @(Get-NvidiaGpu -Devices @($basic)).Count | Should -Be 1
        Get-NvidiaInstalledVersion $basic | Should -BeNullOrEmpty
    }
    It 'ignores other vendors' {
        @(Get-NvidiaGpu -Devices @([pscustomobject]@{ Name = 'AMD Radeon'; PNPDeviceID = 'PCI\VEN_1002&DEV_164E\1' }, [pscustomobject]@{ Name = 'Virtual'; PNPDeviceID = $null })).Count | Should -Be 0
    }
    It 'reads the driver version NVIDIA uses' {
        Get-NvidiaInstalledVersion ([pscustomobject]@{ Name = 'NVIDIA GeForce RTX 4090'; DriverVersion = '32.0.16.2101' }) | Should -Be '621.01'
    }
    It 'tells a notebook from a desktop' {
        Test-NotebookPc -System ([pscustomobject]@{ PCSystemType = 2 }) | Should -BeTrue
        Test-NotebookPc -System ([pscustomobject]@{ PCSystemType = 1 }) | Should -BeFalse
    }
}

Describe 'NVIDIA package checks' {
    It 'accepts only https addresses on nvidia.com: <Url>' -ForEach @(
        @{ Url = 'https://us.download.nvidia.com/Windows/1/a.exe'; Ok = $true }
        @{ Url = 'http://us.download.nvidia.com/Windows/1/a.exe'; Ok = $false }
        @{ Url = 'https://nvidia.com.example.org/a.exe'; Ok = $false }
        @{ Url = 'https://evilnvidia.com/a.exe'; Ok = $false }
        @{ Url = 'not an address'; Ok = $false }
    ) { Test-NvidiaDownloadUrl $Url | Should -Be $Ok }
    It 'refuses a file NVIDIA did not sign' {
        Set-Content "$TestDrive\x.exe" 'x'
        Test-NvidiaSignature "$TestDrive\x.exe" | Should -BeFalse
        # Validly signed, by someone else.
        Test-NvidiaSignature (Join-Path $env:SystemRoot 'explorer.exe') | Should -BeFalse
    }
    It 'matches a card by device id or its own subsystem only: <Id>' -ForEach @(
        @{ Id = 'PCI\VEN_10DE&DEV_2684&SUBSYS_40BF1458&REV_A1\4&1'; Ok = $true }
        @{ Id = 'PCI\VEN_10DE&DEV_2757&SUBSYS_11111028&REV_A1\4&1'; Ok = $true }
        @{ Id = 'PCI\VEN_10DE&DEV_2757&SUBSYS_22221028&REV_A1\4&1'; Ok = $false }
        @{ Id = 'PCI\VEN_10DE&DEV_13C2&SUBSYS_11111028&REV_A1\4&1'; Ok = $false }
        @{ Id = 'PCI\VEN_10DE&DEV_268&SUBSYS_11111028\4&1'; Ok = $false }
    ) {
        $d = Join-Path $TestDrive ([guid]::NewGuid()); New-Item -ItemType Directory $d | Out-Null
        Set-Content "$d\nv_dispi.inf" -Encoding Unicode -Value '%NVIDIA_DEV.2684% = Section001, PCI\VEN_10DE&DEV_2684', '%NVIDIA_DEV.2757% = Section002, PCI\VEN_10DE&DEV_2757&SUBSYS_11111028'
        Test-NvidiaPackageSupports -DriverDir $d -PnpDeviceId $Id | Should -Be $Ok
    }
    It 'maps installer code <Code> with driver "<Now>" to <Want>' -ForEach @(
        @{ Code = 0; Now = '621.40'; Want = 0 }
        @{ Code = 1; Now = '621.40'; Want = 3010 }
        @{ Code = 0; Now = ''; Want = 3010 }
        @{ Code = 1; Now = '621.01'; Want = 1 }
        @{ Code = -469762042; Now = '621.01'; Want = 1 }
    ) { Resolve-NvidiaExit -SetupExit $Code -Installed $Now -Wanted '621.40' | Should -Be $Want }
}

Describe 'NVIDIA driver choices' {
    It 'installs during an update only when asked, and never without admin rights' {
        $bat = Get-Content "$repo\SystemUpdate_Topgrade.bat" -Raw
        $bat | Should -Match 'if "%USER_MODE%"=="1" set "DASHBOARD_NVIDIA="\r?\nif "%DASHBOARD_NVIDIA%"=="1" \('
        @([regex]::Matches($bat, 'Check-NvidiaDriver\.ps1" -LogFile "%LOGFILE%" -Install')).Count | Should -Be 1
        $bat | Should -Match '"%STEAM_STATUS%" "%NVIDIA_STATUS%"\) do'
    }
    It 'passes the install result through: <Code>' -ForEach @(@{ Code = 0; Want = 0 }, @{ Code = 3010; Want = 3010 }, @{ Code = 4; Want = 4 }, @{ Code = 7; Want = 1 }) {
        $d = Join-Path $TestDrive ([guid]::NewGuid()); New-Item -ItemType Directory "$d\steps" | Out-Null
        Copy-Item "$repo\steps\Check-NvidiaDriver.ps1" "$d\steps"
        Set-Content "$d\steps\Nvidia-Helpers.ps1" 'function Get-NvidiaGpu { [pscustomobject]@{ Name = "NVIDIA Test" } }'
        Set-Content "$d\q.ps1" "param([switch]`$DryRun,[switch]`$Install,[switch]`$KeepAudio); if (`$Install) { exit $Code }; 'Newest driver: 621.40'; 'Installed driver: 621.01'"
        & $ps51 -NoProfile -ExecutionPolicy Bypass -Command "`$env:LOCALAPPDATA='$d'; & '$d\steps\Check-NvidiaDriver.ps1' -QueryScript '$d\q.ps1' -Install; exit `$LASTEXITCODE" | Out-Null
        $LASTEXITCODE | Should -Be $Want
    }
    It 'is a New PC phase of its own that a relaunch keeps' {
        $setup = Get-Content "$repo\Setup-NewPC.ps1" -Raw
        $setup | Should -Match "if \(\`$InstallNvidia\)\s+\{ \`$argList \+= '-InstallNvidia' \}"
        $setup | Should -Match 'if \(\$SkipDrivers -and -not \$InstallNvidia\)'
    }
    It 'is never run again by the restart continuation' {
        Get-Content "$repo\steps\Resume-Setup.ps1" -Raw | Should -Not -Match 'InstallNvidia|InstallDrivers'
    }
    It 'is in a preview of the setup, and nothing is installed' {
        $case = Join-Path $TestDrive ([guid]::NewGuid()); New-Item -ItemType Directory $case | Out-Null
        Set-Content "$case\run.ps1" ('$env:LOCALAPPDATA = "' + $case + '"; & "' + $repo + '\Setup-NewPC.ps1" -DryRun -SkipRestorePoint -SkipTweaks -SkipDrivers -InstallNvidia -SkipApps -SkipUpdate -NoToggles; exit $LASTEXITCODE')
        $out = & $ps51 -NoProfile -ExecutionPolicy Bypass -File "$case\run.ps1" | Out-String
        $LASTEXITCODE | Should -Be 0
        $out | Should -Match 'Drivers \(SDIO\)\s+Skipped'
        $out | Should -Match 'Drivers \(NVIDIA\)\s+(DryRun|Skipped\s+no NVIDIA GPU)'
    }
}

Describe 'Optimize only optimizes' {
    It 'leaves out drivers, apps and the full update' {
        Get-Content "$repo\gui\src\app.rs" -Raw | Should -Match '\["-SkipDrivers", "-SkipApps", "-SkipUpdate"\]'
    }
}

Describe 'Upkeep self-update' {
    It 'knows which file each kind of copy needs' {
        $d = Join-Path $TestDrive 'kind'; New-Item -ItemType Directory $d | Out-Null
        Get-UpkeepKind -Root $d -UserMode $false | Should -Be 'portable'
        Get-UpkeepKind -Root $d -UserMode $true | Should -Be 'noadmin'
        Set-Content "$d\unins000.exe" ''
        Get-UpkeepKind -Root $d -UserMode $false | Should -Be 'installed'
        New-Item -ItemType Directory "$d\.git" | Out-Null
        Get-UpkeepKind -Root $d -UserMode $false | Should -Be 'source'
    }
    It 'takes the hash of the exact file' {
        $sums = ('a' * 64) + "  Upkeep-Setup.exe`r`n" + ('b' * 64) + " *Upkeep-Portable.zip`r`n"
        Get-ExpectedHash $sums 'Upkeep-Portable.zip' | Should -Be ('b' * 64)
        { Get-ExpectedHash $sums 'Upkeep-NoAdmin.zip' } | Should -Throw
        { Get-ExpectedHash (('a' * 64) + '  xUpkeep-Setup.exe') 'Upkeep-Setup.exe' } | Should -Throw
    }
    It 'replaces program files and leaves the user''s own' {
        $d = Join-Path $TestDrive 'ok'; New-Item -ItemType Directory "$d\from\steps", "$d\to\steps" | Out-Null
        Set-Content "$d\from\a.txt" 'new'; Set-Content "$d\from\steps\b.ps1" 'new'; Set-Content "$d\to\a.txt" 'old'; Set-Content "$d\to\settings.json" 'mine'
        Install-UpkeepFiles -From "$d\from" -To "$d\to" -Backup "$d\bak"
        Get-Content "$d\to\a.txt" | Should -Be 'new'
        Get-Content "$d\to\steps\b.ps1" | Should -Be 'new'
        Get-Content "$d\to\settings.json" | Should -Be 'mine'
    }
    It 'puts everything back when a file is in use' {
        $d = Join-Path $TestDrive 'busy'; New-Item -ItemType Directory "$d\from", "$d\to" | Out-Null
        foreach ($n in 'a.txt', 'm.txt', 'z.txt') { Set-Content "$d\from\$n" 'new' }
        Set-Content "$d\to\a.txt" 'old'; Set-Content "$d\to\z.txt" 'old'
        $lock = [IO.File]::Open("$d\to\z.txt", 'Open', 'Read', 'Read')
        try { { Install-UpkeepFiles -From "$d\from" -To "$d\to" -Backup "$d\bak" } | Should -Throw '*old version was put back*' } finally { $lock.Close() }
        Get-Content "$d\to\a.txt" | Should -Be 'old'
        Test-Path "$d\to\m.txt" | Should -BeFalse
        Get-Content "$d\to\z.txt" | Should -Be 'old'
    }
    It 'installs nothing when the download changed after it was checked' {
        $d = Join-Path $TestDrive 'tamper'; $s = Join-Path $d ('Upkeep-Update-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory $s, "$d\root" | Out-Null
        Set-Content "$s\Upkeep-Portable.zip" 'changed'
        Set-Content "$d\root\a.txt" 'old'
        & $ps51 -NoProfile -ExecutionPolicy Bypass -Command "`$env:LOCALAPPDATA='$d'; & '$repo\steps\Update-Upkeep.ps1' -Stage Apply -Version 9.9.9 -Root '$d\root' -Exe '$d\root\none.exe' -Staging '$s' -Sha256 '$('0' * 64)'; exit `$LASTEXITCODE" | Out-Null
        $LASTEXITCODE | Should -Be 1
        Get-Content "$d\Upkeep\Reports\update-upkeep.log" -Raw | Should -Match 'FAILED: The downloaded file changed'
        Get-Content "$d\root\a.txt" | Should -Be 'old'
        Test-Path $s | Should -BeFalse
    }
    It 'refuses to update a source checkout' {
        $d = Join-Path $TestDrive 'src'; New-Item -ItemType Directory "$d\.git" | Out-Null
        $out = & $ps51 -NoProfile -ExecutionPolicy Bypass -File "$repo\steps\Update-Upkeep.ps1" -Stage Prepare -Version 9.9.9 -Root $d
        ($out | ConvertFrom-Json).error | Should -Match 'source checkout'
    }
}

Describe 'winget missing from PATH' {
    It 'is found in its own folder' {
        $setup = Get-Content "$repo\Setup-NewPC.ps1" -Raw
        $step = Get-Content "$repo\steps\Update-WingetApps.ps1" -Raw
        foreach ($text in $setup, $step) { $text | Should -Match '\$env:Path \+= ";\$windowsApps"' }
        $step.IndexOf('$env:Path += ";$windowsApps"') | Should -BeLessThan $step.IndexOf('winget is not available - skipping')
    }
}
