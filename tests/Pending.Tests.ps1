# Updates blocked by an open program are installed at the next start.
BeforeAll {
    $repo = Split-Path $PSScriptRoot -Parent
    $ps51 = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
    . "$repo\steps\Pending.ps1"
    $sha = 'a' * 64
    function New-Manifest { param([string]$Installer) "PackageIdentifier: A.B`nInstallerType: not-this-one`nInstallers:`n- Architecture: x64`n  InstallerSha256: $sha`n$Installer`nManifestType: merged`n" }
    # A key of its own stands in for the app's entry in Windows' list.
    $key = 'HKCU:\Software\UpkeepPendingTest'
    function Invoke-Start {
        param([string]$Command, [string]$Installed = '1.0', [string]$Sha, [int]$Tries = 0)
        New-Item $key -Force | Out-Null
        Set-ItemProperty $key DisplayVersion $Installed
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString()); $dir = "$root\A.B"
        New-Item $dir -ItemType Directory | Out-Null
        Copy-Item "$env:SystemRoot\System32\cmd.exe" "$dir\installer.exe"
        if (-not $Sha) { $Sha = (Get-FileHash "$dir\installer.exe").Hash }
        @{ Id = 'A.B'; Name = 'App'; Current = '1.0'; Available = '2.0'; File = 'installer.exe'; Type = 'exe'; Sha256 = $Sha
            Arguments = "/c $Command"; App = "Registry::HKEY_CURRENT_USER\Software\UpkeepPendingTest"; Tries = $Tries } | ConvertTo-Json | Set-Content "$dir\job.json"
        & $ps51 -NoProfile -ExecutionPolicy Bypass -File "$repo\steps\Install-Pending.ps1" -Root $root -TaskName 'Upkeep test: no such task' | Out-Null
        [pscustomobject]@{ Kept = (Test-Path "$dir\job.json"); Log = (Get-Content "$root\last.log" -Raw); Dir = $dir; Root = $root }
    }
}
AfterAll { Remove-Item 'HKCU:\Software\UpkeepPendingTest' -Recurse -Force -ErrorAction SilentlyContinue }

Describe 'reading how to install from winget''s manifest' {
    It 'uses the manifest''s own silent switches' {
        $c = Get-PendingCommand (New-Manifest "  InstallerType: nullsoft`n  Scope: machine`n  ProductCode: OBS Studio`n  InstallerSwitches:`n    Silent: /S`n    SilentWithProgress: /P`n    InstallLocation: /D=<INSTALLPATH>")
        $c.Type | Should -Be 'nullsoft'; $c.Arguments | Should -Be '/S'; $c.ProductCode | Should -Be 'OBS Studio'; $c.Sha256 | Should -Be ('A' * 64)
    }
    It 'knows the usual switches of <Type>' -ForEach @(
        @{ Type = 'inno'; Want = '/VERYSILENT' }, @{ Type = 'wix'; Want = '/quiet /norestart' }, @{ Type = 'burn'; Want = '/quiet /norestart' }
    ) { (Get-PendingCommand (New-Manifest "  InstallerType: $Type")).Arguments | Should -Match $Want }
    It 'leaves alone what it can''t install safely: <Installer>' -ForEach @(
        @{ Installer = '  InstallerType: exe' }, @{ Installer = '  InstallerType: portable' }, @{ Installer = '  InstallerType: msix' }
        @{ Installer = "  InstallerType: inno`n  Scope: user" }, @{ Installer = "  InstallerType: inno`n  UpgradeBehavior: uninstallPrevious" }
        @{ Installer = "  InstallerType: exe`n    Silent: /S /D=<INSTALLPATH>" }
    ) { Get-PendingCommand (New-Manifest $Installer) | Should -BeNullOrEmpty }
}

Describe 'the installs at Windows start' {
    It 'installs, reports it and forgets the update' {
        $r = Invoke-Start 'exit 0'
        $r.Kept | Should -BeFalse
        $r.Log | Should -Match 'App 2\.0: installed when Windows started'
    }
    It 'counts "restart needed" as installed' { (Invoke-Start 'exit 3010').Kept | Should -BeFalse }
    It 'keeps a failed one for the next start, and gives up after three' {
        $r = Invoke-Start 'exit 6'
        $r.Kept | Should -BeTrue
        (Get-Content "$($r.Dir)\job.json" -Raw | ConvertFrom-Json).Tries | Should -Be 1
        $r = Invoke-Start 'exit 6' -Tries 2
        $r.Kept | Should -BeFalse
        $r.Log | Should -Match 'Given up'
    }
    It 'does not run when the app was updated in the meantime' {
        $flag = Join-Path $TestDrive 'must-not-exist'
        $r = Invoke-Start "echo x>$flag" -Installed '3.0'
        $flag | Should -Not -Exist
        $r.Kept | Should -BeFalse
        $r.Log | Should -Match 'not needed any more'
    }
    It 'does not run an installer that was changed' {
        $flag = Join-Path $TestDrive 'must-not-exist-either'
        $r = Invoke-Start "echo x>$flag" -Sha ('B' * 64)
        $flag | Should -Not -Exist
        $r.Log | Should -Match 'has changed'
    }
}

Describe 'the list at the end of a run' {
    It 'separates updates that wait for a start from those that need the user' {
        $dir = Join-Path $TestDrive 'data\Upkeep\Reports'; New-Item $dir -ItemType Directory | Out-Null
        Set-Content "$dir\manual-updates-winget.json" '[{"Id":"A.B","Name":"One","Current":"1","Available":"2","Reason":"in use by x.exe","Fix":"f","AtStart":true},{"Id":"C.D","Name":"Two","Reason":"r","Fix":"f"}]'
        $old = $env:LOCALAPPDATA; $env:LOCALAPPDATA = "$TestDrive\data"
        try { $out = & $ps51 -NoProfile -ExecutionPolicy Bypass -File "$repo\steps\Show-ManualUpdates.ps1" | Out-String } finally { $env:LOCALAPPDATA = $old }
        $out | Should -Match 'Installed when Windows next starts \(1\)'
        $out | Should -Match 'Needs a manual update \(1\)'
    }
}
