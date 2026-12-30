# steps\Check-Updates.ps1 (run by the notification area icon) and the OpenCode
# port case in steps\Invoke-Topgrade.ps1.
BeforeAll {
    $repo = Split-Path $PSScriptRoot -Parent
    $ps51 = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
    function Invoke-Check {
        param([string]$Inventory, [string]$Reports = "$TestDrive\none", [string]$Lock = "$TestDrive\nolock")
        $fake = Join-Path $TestDrive ([guid]::NewGuid().ToString() + '.ps1')
        Set-Content $fake "param([switch]`$InventoryOnly)`n$Inventory"
        # User mode leaves out the scan of this PC's own Windows updates.
        $old = $env:UPKEEP_USER_MODE; $env:UPKEEP_USER_MODE = '1'
        try {
            $out = & $ps51 -NoProfile -ExecutionPolicy Bypass -File "$repo\steps\Check-Updates.ps1" -InventoryScript $fake -ReportDir $Reports -LockDirectory $Lock
        } finally { $env:UPKEEP_USER_MODE = $old }
        ($out | Out-String) | ConvertFrom-Json
    }
    $two = "'[{`"Id`":`"A.One`",`"Name`":`"One`",`"Current`":`"1`",`"Available`":`"2`"},{`"Id`":`"B.Two`",`"Name`":`"Two`",`"Current`":`"1`",`"Available`":`"3`"}]'; exit 0"
}

Describe 'the update check behind the notification area icon' {
    It 'lists each app with its version' {
        $r = Invoke-Check $two
        $r.Status | Should -Be 'ok'
        @($r.Items).Count | Should -Be 2
        $r.Items[0].Key | Should -Be 'winget:A.One@2'
    }
    It 'reports nothing, and no failure, when everything is current' {
        $r = Invoke-Check "'[]'; exit 0"
        $r.Status | Should -Be 'ok'
        @($r.Items).Count | Should -Be 0
    }
    It 'leaves out a version Upkeep already could not install, but not an app that was only open' {
        $dir = Join-Path $TestDrive 'reports'; New-Item $dir -ItemType Directory | Out-Null
        Set-Content "$dir\manual-updates-winget.json" '[{"Id":"A.One","Available":"2","InUse":false},{"Id":"B.Two","Available":"3","InUse":true}]'
        $r = Invoke-Check $two $dir
        @($r.Items).Key | Should -Be 'winget:B.Two@3'
    }
    It 'never calls a failed listing up to date' {
        (Invoke-Check "'winget broke'; exit 1").Status | Should -Be 'partial'
        (Invoke-Check "'not json'; exit 0").Status | Should -Be 'partial'
    }
    It 'does not list while an update runs' {
        $lock = Join-Path $TestDrive 'lock'; New-Item $lock -ItemType Directory | Out-Null
        $me = Get-CimInstance Win32_Process -Filter "ProcessId = $PID"
        @{ ProcessId = $PID; Created = $me.CreationDate.ToUniversalTime().Ticks.ToString() } | ConvertTo-Json | Set-Content "$lock\owner.json"
        $r = Invoke-Check "throw 'must not run'" "$TestDrive\none" $lock
        $r.Status | Should -Be 'busy'
    }
}

Describe 'OpenCode on a port Windows has reserved' {
    BeforeAll {
        function Invoke-FakeTopgrade {
            param([string[]]$Lines)
            $fake = Join-Path $TestDrive ([guid]::NewGuid().ToString() + '.cmd')
            Set-Content $fake (@('@echo off') + @($Lines | ForEach-Object { "echo $_" }) + 'exit /b 1') -Encoding ASCII
            $appData = Join-Path $TestDrive ([guid]::NewGuid().ToString())
            $old = $env:LOCALAPPDATA; $env:LOCALAPPDATA = $appData
            try { $out = & $ps51 -NoProfile -ExecutionPolicy Bypass -File "$repo\steps\Invoke-Topgrade.ps1" -ConfigPath 'unused.toml' -Executable $fake | Out-String; $code = $LASTEXITCODE }
            finally { $env:LOCALAPPDATA = $old }
            [pscustomobject]@{ Code = $code; Output = $out; Report = "$appData\Upkeep\Reports\manual-updates-opencode.json" }
        }
        $port = 'Error: Managed service port 28894 on 127.0.0.1 is in a range Windows reserves (28804-28903).'
    }
    It 'is listed with the fix instead of failing the run' {
        $r = Invoke-FakeTopgrade $port, 'rustup: OK', 'OpenCode: FAILED'
        $r.Code | Should -Be 0
        (Get-Content $r.Report -Raw | ConvertFrom-Json).Fix | Should -Match 'opencode service set port \d+'
    }
    It 'stays an error when something else failed too' {
        $r = Invoke-FakeTopgrade $port, 'pip3: FAILED', 'OpenCode: FAILED'
        $r.Code | Should -Be 1
        $r.Report | Should -Not -Exist
    }
    It 'stays an error when OpenCode failed for another reason' {
        (Invoke-FakeTopgrade 'Error: network down', 'OpenCode: FAILED').Code | Should -Be 1
    }
}
