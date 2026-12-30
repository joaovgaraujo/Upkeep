BeforeAll {
    $repoRoot = Split-Path $PSScriptRoot -Parent
    $windowsPowerShell = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
    function Invoke-FakeWinget {
        param([ValidateSet('inventory-error','bulk-error','pending','recovered','current','localized','retry','selected','ignored','empty-selection','inventory','nonadmin','nonadmin-timeout','tight','unknown-installed','portable-lost','tech-mismatch','edge','winget-itself','git-in-use','success-pending','noop-known','battlenet','restart-pending','parallel','busy','prefetch','prefetch-stuck','tight-source','download-403','pwsh-msix','hash-mismatch','obs-in-use','obs-in-use-2','app-in-use','epic-new','nonadmin-locked','nonadmin-denied','nonadmin-portable','nonadmin-portable-timeout')][string]$Scenario)
        $case = Join-Path $TestDrive ([guid]::NewGuid().ToString())
        New-Item $case -ItemType Directory | Out-Null
        Copy-Item "$repoRoot\steps\Update-WingetApps.ps1", "$repoRoot\steps\Deelevate.ps1", "$repoRoot\steps\InUse.ps1", "$repoRoot\steps\Pending.ps1", "$repoRoot\steps\Install-Pending.ps1" $case
        if ($Scenario -like 'nonadmin*') {
            Add-Content "$case\Deelevate.ps1" @'
function Test-Elevated { $true }
function Invoke-Deelevated {
    param($Command)
    Add-Content "$PSScriptRoot\calls.txt" 'NORMAL_USER_RETRY'
    if ($env:UPKEEP_FIXTURE_TIMEOUT -eq '1') { return [pscustomobject]@{ Status='TimedOut'; ExitCode=1; Output='may still be running' } }
    if ($env:UPKEEP_FIXTURE_LOCKED -eq '1') {
        return [pscustomobject]@{ Status='Completed'; ExitCode=-1978335229; Output="Starting package install...`r`nAn unexpected error occurred while executing the command:`r`nremove: Access is denied.: `"$env:LOCALAPPDATA\Packages\uv\uv.exe`"`r`nInstaller failed with exit code: 0x8a150003 : Executing command failed" }
    }
    $global:normalUpdated = $true
    # The normal-user lane runs in its own runspace, which does not share $global:.
    Set-Content "$PSScriptRoot\normal-updated" ''
    [pscustomobject]@{ Status='Completed'; ExitCode=0; Output='updated as normal user' }
}
'@
        }
        $wrapper = @'
$env:LOCALAPPDATA = $PSScriptRoot
$env:TEMP = Join-Path $PSScriptRoot 'tmp'; New-Item $env:TEMP -ItemType Directory -Force | Out-Null
$global:scan = 0
$global:normalUpdated = $false
if ('SCENARIO' -like 'nonadmin-portable*') { New-Item "$PSScriptRoot\Microsoft\WinGet\Packages\Fixture.App_Source" -ItemType Directory -Force | Out-Null }
$env:UPKEEP_PREFETCH_STALL_SEC = '3'
$env:UPKEEP_FIXTURE_TIMEOUT = if ('SCENARIO' -in @('nonadmin-timeout','nonadmin-portable-timeout')) { '1' } else { '0' }
$env:UPKEEP_FIXTURE_LOCKED = if ('SCENARIO' -in @('nonadmin-locked','nonadmin-denied')) { '1' } else { '0' }
Remove-Item Env:UPKEEP_SELECTED_IDS -ErrorAction SilentlyContinue
function winget {
    # Downloads and lanes call this from several runspaces at once: retry on a locked log.
    for ($try = 0; $try -lt 50; $try++) { try { [IO.File]::AppendAllText("$env:LOCALAPPDATA\calls.txt", ($args -join ' ') + "`r`n"); break } catch { Start-Sleep -Milliseconds 20 } }
    $global:LASTEXITCODE = 0
    if ($args[0] -eq 'download') {
        # A download that never finishes (two downloads colliding on one file).
        if ('SCENARIO' -eq 'prefetch-stuck') { Start-Sleep -Seconds 600; return }
        if ('SCENARIO' -eq 'prefetch') {
            $dir = $args[$args.IndexOf('-d') + 1]; $id = $args[$args.IndexOf('--id') + 1]
            New-Item $dir -ItemType Directory -Force | Out-Null
            Set-Content "$dir\installer.exe" 'fixture installer'
            Set-Content "$dir\$id.yaml" "PackageIdentifier: $id`nPackageVersion: 2`nInstallers:`n- InstallerSha256: $('ab' * 32)"
        }
        return
    }
    if ($args[0] -eq 'show') {
        if ('SCENARIO' -in @('parallel','busy','prefetch','prefetch-stuck')) { if ($args -contains 'Fixture.Other') { 'Installer Type: exe' } else { 'Installer Type: msi' } }
        return
    }
    if ($args -contains '--id' -and 'SCENARIO' -in @('parallel','prefetch','prefetch-stuck')) { 'Successfully installed'; return }
    if ($args -contains '--id' -and 'SCENARIO' -eq 'busy') {
        if ($args -contains 'Fixture.Other' -and -not (Test-Path "$env:LOCALAPPDATA\busy-once")) {
            New-Item "$env:LOCALAPPDATA\busy-once" -ItemType File | Out-Null
            $global:LASTEXITCODE = 1618; 'Another installation is already in progress.'; return
        }
        'Successfully installed'; return
    }
    if ('SCENARIO' -in @('parallel','busy','prefetch','prefetch-stuck') -and $args -notcontains '--id' -and $global:scan -ge 1) { $global:scan++; return }
    if ($args -contains '--all') {
        if ('SCENARIO' -eq 'bulk-error') { $global:LASTEXITCODE = 1 }
        return
    }
    if ('SCENARIO' -eq 'portable-lost') {
        # winget lists the portable package as upgradable but `upgrade --id` cannot match it.
        if ($args[0] -eq 'install' -and $args -contains '--force') { $global:normalUpdated = $true; 'Successfully installed'; return }
        if ($args -contains '--id') { $global:LASTEXITCODE = -1978335212; 'No installed package found matching input criteria.'; return }
    }
    if ($args -contains '--id' -and 'SCENARIO' -eq 'success-pending') { return }
    if ($args -contains '--id' -and 'SCENARIO' -eq 'restart-pending') { 'Successfully installed. Restart the application to complete the upgrade.'; return }
    if ($args -contains '--id' -and 'SCENARIO' -eq 'download-403') { $global:LASTEXITCODE = -2145844845; 'Download request status is not success.'; '0x80190193 : Forbidden (403).'; return }
    if ($args -contains '--id' -and 'SCENARIO' -eq 'hash-mismatch') { $global:LASTEXITCODE = -1978335215; 'Installer hash does not match; this cannot be overridden when running as admin'; return }
    if ($args -contains '--id' -and 'SCENARIO' -eq 'obs-in-use') { $global:LASTEXITCODE = -1978335226; 'Installer failed with exit code: 6'; return }
    if ($args -contains '--id' -and 'SCENARIO' -eq 'obs-in-use-2') { $global:LASTEXITCODE = -1978334959; 'Installer failed with exit code: 6'; return }
    if ($args -contains '--id' -and 'SCENARIO' -eq 'app-in-use') { $global:LASTEXITCODE = -1978334959; 'localized text'; return }
    if ($args -contains '--id' -and 'SCENARIO' -eq 'pwsh-msix') { $global:LASTEXITCODE = -1978335212; 'No installed package found matching input criteria.'; return }
    if ($args -contains '--id' -and 'SCENARIO' -eq 'tech-mismatch') { $global:LASTEXITCODE = -1978335090; 'The install technology of the newer version specified is different from the current version installed.'; return }
    # App Installer upgrades fine, but winget keeps listing the old version.
    if ($args -contains '--id' -and 'SCENARIO' -eq 'winget-itself') { 'Successfully installed'; return }
    if ($args -contains '--id' -and 'SCENARIO' -like 'nonadmin*') { $global:LASTEXITCODE = -1978335146; 'localized refusal'; return }
    if ($args -contains '--id') { $global:LASTEXITCODE = 1; 'fixture installer failed'; return }
    $global:scan++
    if ($global:normalUpdated -or (Test-Path "$env:LOCALAPPDATA\normal-updated")) { return }
    if ('SCENARIO' -eq 'inventory-error') { $global:LASTEXITCODE = 1; 'fixture source error'; return }
    if ('SCENARIO' -in @('bulk-error','current')) { return }
    if ('SCENARIO' -eq 'recovered' -and $global:scan -ge 3) { return }
    if ('SCENARIO' -eq 'tight') {
        # Real winget output: 'Version' and 'Unknown' are equally wide, so only one space separates the labels.
        'Name              Id                Version Available Source'
        '-' * 60
        'DiskGenius V6.0.0 Eassos.DiskGenius Unknown 6.0.0     winget'
        ''
        return
    }
    if ('SCENARIO' -eq 'tight-source') {
        # Real output (2026-11-13): '2.0.7.890' is exactly as wide as 'Available', so one space separates 'Available Source'.
        'Name                              Id                                       Version   Available Source'
        '-' * 101
        'GitHub Copilot CLI                GitHub.Copilot                           1.0.109   1.0.111   winget'
        'Snappy Driver Installer Origin    GlennDelahoy.SnappyDriverInstallerOrigin 2.0.6.889 2.0.7.890 winget'
        'Telegram Desktop                  Telegram.TelegramDesktop                 7.4.2     7.4.3     winget'
        '3 upgrades available.'
        ''
        return
    }
    if ('SCENARIO' -eq 'unknown-installed') {
        # DisplayVersion is empty, so winget reports Unknown and offers an OLDER build than the name shows.
        '{0,-20}{1,-35}{2,-15}{3,-15}Source' -f 'Name','Id','Version','Available'
        '-' * 100
        '{0,-20}{1,-35}{2,-15}{3,-15}winget' -f 'DiskGenius V6.2.0','Eassos.DiskGenius','Unknown','6.0.0'
        '{0,-20}{1,-35}{2,-15}{3,-15}winget' -f 'Fixture','Fixture.App','1','2'
        ''
        return
    }
    if ('SCENARIO' -eq 'localized') {
        '{0,-20}{1,-35}{2,-15}{3,-15}Fonte' -f 'Nome','Id','Versao','Disponivel'
    } else { '{0,-20}{1,-35}{2,-15}{3,-15}Source' -f 'Name','Id','Version','Available' }
    '-' * 100
    if ('SCENARIO' -eq 'winget-itself') { '{0,-20}{1,-35}{2,-15}{3,-15}winget' -f 'App Installer','Microsoft.AppInstaller','1.26.509.0','1.29.380'; ''; return }
    if ('SCENARIO' -eq 'edge') { '{0,-20}{1,-35}{2,-15}{3,-15}winget' -f 'Microsoft Edge','Microsoft.Edge','154.0.1','154.0.2'; ''; return }
    if ('SCENARIO' -eq 'battlenet') { '{0,-20}{1,-35}{2,-15}{3,-15}winget' -f 'Battle.net','Blizzard.BattleNet','Unknown','2.0.0.4232'; ''; return }
    if ('SCENARIO' -eq 'pwsh-msix') { '{0,-20}{1,-35}{2,-15}{3,-15}winget' -f 'PowerShell','Microsoft.PowerShell','7.6.10.0','7.7.0.0'; ''; return }
    if ('SCENARIO' -eq 'epic-new') { '{0,-20}{1,-35}{2,-15}{3,-15}winget' -f 'Epic Games Launcher','EpicGames.EpicGamesLauncher','0.139.0','1.3.210.0'; ''; return }
    if ('SCENARIO' -like 'obs-in-use*') { '{0,-20}{1,-35}{2,-15}{3,-15}winget' -f 'OBS Studio','OBSProject.OBSStudio','33.0.1','33.0.3'; ''; return }
    if ('SCENARIO' -eq 'git-in-use') { '{0,-20}{1,-35}{2,-15}{3,-15}winget' -f 'Git','Git.Git','2.56.0','2.56.0.3'; ''; return }
    '{0,-20}{1,-35}{2,-15}{3,-15}winget' -f 'Fixture','Fixture.App','1','2'
    if ('SCENARIO' -in @('retry','selected','ignored','empty-selection','inventory','parallel','busy','prefetch','prefetch-stuck')) { '{0,-20}{1,-35}{2,-15}{3,-15}winget' -f 'Other','Fixture.Other','1','2' }
    ''
}
try {
if ('SCENARIO' -in @('inventory','tight-source')) { &"$PSScriptRoot\Update-WingetApps.ps1" -InventoryOnly; exit $LASTEXITCODE }
# A Git Bash process running from wherever Git is installed on this machine.
function Get-CimInstance {
    if ($args[0] -ne 'Win32_Process') { return CimCmdlets\Get-CimInstance @args }
    if ('SCENARIO' -eq 'nonadmin-locked') { return @(1..3 | ForEach-Object { [pscustomobject]@{ Name = 'uv.exe'; ProcessId = $_; ExecutablePath = "$env:LOCALAPPDATA\Packages\uv\uv.exe" } }) }
    if ('SCENARIO' -ne 'git-in-use') { return @() }
    $g = (Get-ItemProperty 'HKLM:\SOFTWARE\GitForWindows' -ErrorAction SilentlyContinue).InstallPath
    if (-not $g) { $g = Join-Path $env:ProgramFiles 'Git' }
    @([pscustomobject]@{ Name = 'bash.exe'; ProcessId = 1; ExecutablePath = (Join-Path $g 'usr\bin\bash.exe') })
}
if ('SCENARIO' -eq 'portable-lost') { New-Item "$env:LOCALAPPDATA\Microsoft\WinGet\Packages\Fixture.App_Microsoft.Winget.Source_8wekyb3d8bbwe" -ItemType Directory -Force | Out-Null }
# Stands in for the real move: records the call and clears the inventory.
if ('SCENARIO' -eq 'pwsh-msix') { Set-Content "$PSScriptRoot\Move-PowerShellToMsix.ps1" '$global:normalUpdated = $true; Add-Content "$PSScriptRoot\calls.txt" MOVE_PWSH; [pscustomobject]@{ Status = ''moved'' }' }
if ('SCENARIO' -eq 'selected') { $env:UPKEEP_SELECTED_IDS = '["Fixture.App"]' }
if ('SCENARIO' -eq 'empty-selection') { $env:UPKEEP_SELECTED_IDS = '[]' }
if ('SCENARIO' -eq 'ignored') {
    New-Item "$env:LOCALAPPDATA\Upkeep" -ItemType Directory -Force | Out-Null
    Set-Content "$env:LOCALAPPDATA\Upkeep\winget-ignore.json" '["Fixture.Other"]'
}
if ('SCENARIO' -eq 'noop-known') {
    New-Item "$env:LOCALAPPDATA\Upkeep\Reports" -ItemType Directory -Force | Out-Null
    Set-Content "$env:LOCALAPPDATA\Upkeep\Reports\winget-noop-installs.json" '{"Fixture.App":"2"}'
}
if ('SCENARIO' -eq 'retry') {
    New-Item "$env:LOCALAPPDATA\Upkeep\Reports" -ItemType Directory -Force | Out-Null
    Set-Content "$env:LOCALAPPDATA\Upkeep\Reports\winget-failed.json" '["Fixture.App"]'
    & "$PSScriptRoot\Update-WingetApps.ps1" -NoChocoFallback -NoDeelevatedRetry -RetryFailed
} elseif ('SCENARIO' -like 'nonadmin*') { & "$PSScriptRoot\Update-WingetApps.ps1" -NoChocoFallback }
else { & "$PSScriptRoot\Update-WingetApps.ps1" -NoChocoFallback -NoDeelevatedRetry }
exit $LASTEXITCODE
} catch { Write-Output $_.Exception.Message; exit 1 }
'@
        Set-Content "$case\wrapper.ps1" $wrapper.Replace('SCENARIO', $Scenario)
        & $windowsPowerShell -NoProfile -ExecutionPolicy Bypass -File "$case\wrapper.ps1" *> "$case\output.txt"
        $code = $LASTEXITCODE
        $manualFile = "$case\Upkeep\Reports\manual-updates-winget.json"
        $failedFile = "$case\Upkeep\Reports\winget-failed.json"
        [pscustomobject]@{ Path="$case\x"; Code=$code; Output=(Get-Content "$case\output.txt" -Raw); Calls=(Get-Content "$case\calls.txt" -Raw)
            Manual=$(if (Test-Path $manualFile) { @(Get-Content $manualFile -Raw | ConvertFrom-Json) } else { @() })
            Failed=$(if (Test-Path $failedFile) { @(Get-Content $failedFile -Raw | ConvertFrom-Json) } else { @() }) }
    }
}
Describe 'Winget results with fake inventory and installers' {
    It 'reports a failed inventory instead of claiming nothing is pending' {
        (Invoke-FakeWinget inventory-error).Code | Should -Be 1
    }
    It 'preserves a failed bulk command even when snapshots are empty' {
        (Invoke-FakeWinget bulk-error).Code | Should -Be 1
    }
    It 'reports unresolved upgrades after the individual retry' {
        $run = Invoke-FakeWinget pending
        $run.Code | Should -Be 1
        $run.Output | Should -Match 'could not update 1 package'
    }
    It 'returns success when a final inventory confirms recovery' {
        (Invoke-FakeWinget recovered).Code | Should -Be 0
    }
    It 'returns success when nothing needs updating' {
        (Invoke-FakeWinget current).Code | Should -Be 0
    }
    It 'parses translated inventory headings' {
        $r=Invoke-FakeWinget localized
        $r.Code | Should -Be 1
        $r.Output | Should -Match 'Fixture.App'
    }
    It 'parses headings winget separates with a single space' {
        $r = Invoke-FakeWinget tight
        $r.Output | Should -Not -Match 'Unrecognized winget inventory columns'
        $r.Output | Should -Match 'Eassos.DiskGenius'
    }
    It 'does not reinstall or downgrade an Unknown-version app whose name shows a newer version' {
        $r = Invoke-FakeWinget unknown-installed
        $r.Output | Should -Match 'Eassos.DiskGenius : skipped'
        $r.Calls | Should -Match '--id Fixture.App'
        $r.Calls | Should -Not -Match '--all|--id Eassos.DiskGenius'
    }
    It 'retries the recorded app without a bulk update or unrelated installs' {
        $r=Invoke-FakeWinget retry
        $r.Code | Should -Be 1
        $r.Calls | Should -Match '--id Fixture.App'
        $r.Calls | Should -Not -Match '--all|--id Fixture.Other'
    }
    It 'takes App Installer''s success at its word instead of reinstalling it' {
        $r = Invoke-FakeWinget winget-itself
        $r.Code | Should -Be 0
        $r.Output | Should -Match 'App Installer is winget itself'
        ([regex]::Matches($r.Calls, '--id Microsoft.AppInstaller')).Count | Should -Be 1
        $r.Failed.Count | Should -Be 0
    }
}

Describe 'Etcher per-user installer' {
    BeforeAll {
        $ast = [System.Management.Automation.Language.Parser]::ParseFile("$repoRoot/steps/Update-WingetApps.ps1", [ref]$null, [ref]$null)
        $fn = $ast.Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Invoke-WingetUpgrade' }, $true)
        . ([scriptblock]::Create($fn.Extent.Text))
        function Test-Elevated { $true }
        function Get-InstallScope { param($Id) 'user' }
        function Invoke-Deelevated { param($Command) }
    }
    BeforeEach {
        $script:etcherWorkerAttempt = $null
        $NoDeelevatedRetry = $false
    }
    It 'runs the per-user installer once even if its worker times out' {
        Mock Invoke-Deelevated { [pscustomobject]@{ ExitCode = 1; Status = 'TimedOut'; Output = 'Installer may still be running' } }
        $first = Invoke-WingetUpgrade -Id 'Balena.Etcher'
        $second = Invoke-WingetUpgrade -Id 'Balena.Etcher'
        $first.ExitCode | Should -Be 1
        $second.Output | Should -Match 'still be running'
        Should -Invoke Invoke-Deelevated -Times 1 -Exactly -ParameterFilter { $Command -match '--id Balena.Etcher --exact' }
    }
    It 'honors disabled normal-user execution without falling back to elevation' {
        $NoDeelevatedRetry = $true
        Mock Invoke-Deelevated { throw 'must not start' }
        (Invoke-WingetUpgrade -Id 'Balena.Etcher').ExitCode | Should -Be 1
        Should -Invoke Invoke-Deelevated -Times 0 -Exactly
    }
}

Describe 'Portable package winget cannot match for upgrade' {
    It 'reinstalls it with --force and confirms with another inventory' {
        $r = Invoke-FakeWinget portable-lost
        $r.Code | Should -Be 0
        $r.Calls | Should -Match 'install --id Fixture.App --exact --force'
        $r.Output | Should -Match 'reinstalled at the new version'
    }
    It 'does not force-install a non-portable app that winget cannot match' {
        $r = Invoke-FakeWinget pending
        $r.Calls | Should -Not -Match 'install --id'
    }
}

Describe 'Reviewed update boundaries' {
    It 'only upgrades explicitly selected IDs' {
        $r = Invoke-FakeWinget selected
        $r.Output | Should -Match '\(1/1\) Fixture.App 1 -> 2'
        $r.Calls | Should -Match '--id Fixture.App'
        $r.Calls | Should -Not -Match '--all|--id Fixture.Other'
    }
    It 'keeps ignored apps out of automatic and retry passes' {
        $r = Invoke-FakeWinget ignored
        $r.Calls | Should -Match '--id Fixture.App'
        $r.Calls | Should -Not -Match '--all|--id Fixture.Other'
        $r.Output | Should -Not -Match 'still has 2 pending'
    }
    It 'does not interpret an empty selection as update all' {
        $r = Invoke-FakeWinget empty-selection
        $r.Code | Should -Be 0
        $r.Calls | Should -Not -Match '--all|--id'
    }
    It 'checks without invoking an installer and emits a JSON array' {
        $r = Invoke-FakeWinget inventory
        $r.Code | Should -Be 0
        $r.Calls | Should -Not -Match '--all|--id'
        $items = @(($r.Output | ConvertFrom-Json))
        $items.Count | Should -Be 2
        $items[0].Current | Should -Be '1'
        $items[0].Available | Should -Be '2'
    }
}

Describe 'Installer prohibits elevation recovery' {
    It 'retries as normal user and confirms success with another inventory' {
        $r = Invoke-FakeWinget nonadmin
        $r.Code | Should -Be 0
        $r.Calls | Should -Match 'NORMAL_USER_RETRY'
        $r.Output | Should -Match 'upgraded unelevated'
    }
    It 'reports a still-running installer without a forced retry' {
        $r = Invoke-FakeWinget nonadmin-timeout
        $r.Code | Should -Be 1
        $r.Output | Should -Match 'TimedOut.*may still be running'
        $r.Calls | Should -Not -Match '--force'
        ([regex]::Matches($r.Calls,'NORMAL_USER_RETRY')).Count | Should -Be 1
    }
}

Describe 'Apps winget cannot update here are reported, not failed' {
    It 'lists an installer-type change for a manual update and exits 3' {
        $r = Invoke-FakeWinget tech-mismatch
        $r.Code | Should -Be 3
        $r.Output | Should -Not -Match '\[error\]'
        $r.Manual.Count | Should -Be 1
        $r.Manual[0].Id | Should -Be 'Fixture.App'
        $r.Manual[0].Fix | Should -Match 'winget uninstall --id Fixture.App'
        @($r.Failed | Where-Object { $_ }).Count | Should -Be 0
    }
    It 'never runs winget for Edge and never suggests uninstalling it' {
        $r = Invoke-FakeWinget edge
        $r.Code | Should -Be 3
        $r.Calls | Should -Not -Match 'upgrade --id Microsoft.Edge|--all'
        $r.Manual[0].Fix | Should -Match 'edge://settings/help'
        $r.Output | Should -Not -Match 'winget uninstall --id Microsoft.Edge'
    }
    It 'does not start the Git installer while Git is in use and lists it instead' {
        $r = Invoke-FakeWinget git-in-use
        $r.Code | Should -Be 3
        $r.Calls | Should -Not -Match 'upgrade --id Git.Git'
        $r.Manual[0].Id | Should -Be 'Git.Git'
        $r.Manual[0].Reason | Should -Match 'in use by bash.exe'
        @($r.Failed | Where-Object { $_ }).Count | Should -Be 0
    }
    It 'lists an app whose installer reports success but whose version never moves' {
        $r = Invoke-FakeWinget success-pending
        $r.Code | Should -Be 3
        $r.Manual[0].Id | Should -Be 'Fixture.App'
        $r.Manual[0].Reason | Should -Match 'reports success'
        $r.Output | Should -Not -Match '\[error\]'
        (Get-Content "$(Split-Path $r.Path)\Upkeep\Reports\winget-noop-installs.json" -Raw | ConvertFrom-Json).'Fixture.App' | Should -Be '2'
    }
    It 'does not run an installer again that did nothing for the same version last run' {
        $r = Invoke-FakeWinget noop-known
        $r.Code | Should -Be 3
        $r.Calls | Should -Not -Match 'upgrade --id Fixture.App|--all'
        $r.Manual[0].Id | Should -Be 'Fixture.App'
        $r.Output | Should -Match 'not run again'
    }
    It 'leaves Battle.net to its own updater instead of failing on its install location' {
        $r = Invoke-FakeWinget battlenet
        $r.Code | Should -Be 0
        $r.Calls | Should -Not -Match 'upgrade --id Blizzard.BattleNet|--all'
        $r.Output | Should -Match 'Blizzard.BattleNet : skipped - Battle.net updates itself'
    }
    It 'says a staged packaged app finishes on restart and does not record it as a no-op' {
        $r = Invoke-FakeWinget restart-pending
        $r.Code | Should -Be 3
        $r.Manual[0].Reason | Should -Match 'when the app restarts'
        Test-Path "$(Split-Path $r.Path)\Upkeep\Reports\winget-noop-installs.json" | Should -BeFalse
    }
    It 'updates a portable app of this account as the normal user, without an elevated attempt' {
        $r = Invoke-FakeWinget nonadmin-portable
        $r.Code | Should -Be 0
        $r.Output | Should -Match 'portable apps of your account'
        $r.Output | Should -Match 'Fixture.App finished in \d+s \(exit 0\), as your normal user'
        ([regex]::Matches($r.Calls, 'NORMAL_USER_RETRY')).Count | Should -Be 1
        $r.Calls | Should -Not -Match 'upgrade --id Fixture.App'
    }
    It 'never starts a portable app''s update twice when the first may still be running' {
        $r = Invoke-FakeWinget nonadmin-portable-timeout
        $r.Code | Should -Be 1
        $r.Output | Should -Match 'may still be running - not started again'
        ([regex]::Matches($r.Calls, 'NORMAL_USER_RETRY')).Count | Should -Be 1
        $r.Calls | Should -Not -Match 'upgrade --id Fixture.App'
    }
    It 'installs a non-MSI package in a second lane alongside an MSI one' {
        $r = Invoke-FakeWinget parallel
        $r.Code | Should -Be 0
        $r.Output | Should -Match '1 of 2 package\(s\) install in a second lane'
        $r.Output | Should -Match 'Fixture.Other finished in \d+s \(exit 0\), second lane'
        $r.Calls | Should -Match 'upgrade --id Fixture.App'
        $r.Calls | Should -Match 'upgrade --id Fixture.Other'
    }
    It 'installs a second-lane package again, alone, when Windows Installer was busy' {
        $r = Invoke-FakeWinget busy
        $r.Code | Should -Be 0
        $r.Output | Should -Match 'another installation was in progress'
        $r.Output | Should -Match 'Fixture.Other 1 -> 2 \(again, alone\)'
        ([regex]::Matches($r.Calls, 'upgrade --id Fixture.Other')).Count | Should -Be 2
    }
    It 'downloads ahead into winget''s cache before installing' {
        $r = Invoke-FakeWinget prefetch
        $r.Code | Should -Be 0
        $r.Output | Should -Match 'Downloaded ahead: 2 of 2'
        $r.Calls | Should -Match 'download --id Fixture.App'
        Test-Path "$(Split-Path $r.Path)\tmp\WinGet\Fixture.Other.2\$('ab' * 32)" | Should -BeTrue
    }
    It 'stops waiting for a download that never finishes, in both lanes' {
        $watch = [Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-FakeWinget prefetch-stuck
        $watch.Elapsed.TotalSeconds | Should -BeLessThan 120
        $r.Code | Should -Be 0
        $r.Output | Should -Match 'Fixture.App : its download had not grown for .* winget downloads it during the install'
        $r.Output | Should -Match 'Fixture.Other : its download had not grown'
        $r.Output | Should -Match 'Fixture.App finished in \d+s \(exit 0\)'
        $r.Output | Should -Match 'Fixture.Other finished in \d+s \(exit 0\), second lane'
        $r.Output | Should -Match 'Downloaded ahead: 0 of 2'
    }
    It 'reads the table when Available and Source are one space apart' {
        $r = Invoke-FakeWinget tight-source
        $r.Code | Should -Be 0
        # Not piped: Windows PowerShell 5.1 pipes a JSON array as one object.
        $parsed = ConvertFrom-Json ($r.Output.Trim())
        $json = @($parsed)
        $json.Count | Should -Be 3
        ($json | Where-Object Id -eq 'Telegram.TelegramDesktop').Available | Should -Be '7.4.3'
        ($json | Where-Object Id -eq 'GlennDelahoy.SnappyDriverInstallerOrigin').Available | Should -Be '2.0.7.890'
    }
    It 'keeps genuine installer failures as errors' {
        $r = Invoke-FakeWinget pending
        $r.Code | Should -Be 1
        $r.Manual.Count | Should -Be 0
        @($r.Failed) | Should -Contain 'Fixture.App'
    }
}

Describe 'PowerShell 7.7 and broken download links' {
    It 'moves PowerShell from the MSI to the MSIX package when winget cannot match it' {
        $r = Invoke-FakeWinget pwsh-msix
        $r.Calls | Should -Match 'MOVE_PWSH'
        $r.Code | Should -Be 0
        $r.Failed.Count | Should -Be 0
    }
    It 'lists a file the publisher replaced, and never skips the hash check' {
        $r = Invoke-FakeWinget hash-mismatch
        $r.Code | Should -Be 3
        $r.Manual[0].Id | Should -Be 'Fixture.App'
        $r.Manual[0].Reason | Should -Match 'SHA-256 differs'
        $r.Output | Should -Not -Match '\[error\]'
        $r.Calls | Should -Not -Match 'ignore-security-hash|--force'
    }
    It 'says what keeps OBS from updating' {
        $r = Invoke-FakeWinget obs-in-use
        $r.Code | Should -Be 3
        $r.Manual[0].Reason | Should -Match 'virtual camera'
        $r.Output | Should -Not -Match '\[error\]'
    }
    It 'says the same with the exit code newer packages give (2026-12-30)' {
        $r = Invoke-FakeWinget obs-in-use-2
        $r.Code | Should -Be 3
        $r.Manual[0].Reason | Should -Match 'virtual camera'
        $r.Manual[0].InUse | Should -BeTrue
        $r.Output | Should -Not -Match '\[error\]'
    }
    It 'does not offer the legacy Epic launcher as an update of the new one' {
        $r = Invoke-FakeWinget epic-new
        $r.Code | Should -Be 0
        $r.Manual.Count | Should -Be 0
        $r.Calls | Should -Not -Match '--id EpicGames'
        $r.Output | Should -Match "Epic's new launcher \(0\.139\.0\) updates itself"
    }
    It 'names the programs that have a DLL loaded' {
        . "$repoRoot\steps\InUse.ps1"
        @(Get-ModuleUsers 'kernel32.dll').Count | Should -BeGreaterThan 0
        @(Get-ModuleUsers 'no-such-module-upkeep.dll').Count | Should -Be 0
    }
    It 'lists any app winget reports as in use, in any language' {
        $r = Invoke-FakeWinget app-in-use
        $r.Code | Should -Be 3
        $r.Manual[0].Reason | Should -Match 'is open'
        $r.Manual[0].Fix | Should -Match 'winget upgrade --id Fixture.App -e'
    }
    It 'lists a portable app that is running, with the programs using it' {
        $r = Invoke-FakeWinget nonadmin-locked
        $r.Code | Should -Be 3
        $r.Manual[0].Reason | Should -Be 'it is in use by uv.exe x3'
        $r.Output | Should -Not -Match '\[error\]'
    }
    It 'keeps a refused file that nothing is using as an error' {
        $r = Invoke-FakeWinget nonadmin-denied
        $r.Code | Should -Be 1
        $r.Manual.Count | Should -Be 0
    }
    It 'lists a download the publisher refuses (403) as a manual update, not an error' {
        $r = Invoke-FakeWinget download-403
        $r.Code | Should -Be 3
        $r.Manual[0].Id | Should -Be 'Fixture.App'
        $r.Manual[0].Reason | Should -Match '403 Forbidden'
        $r.Output | Should -Not -Match '\[error\]'
    }
}

Describe 'Closing an app before its installer runs' {
    BeforeAll {
        $ast = [System.Management.Automation.Language.Parser]::ParseFile("$repoRoot/steps/Update-WingetApps.ps1", [ref]$null, [ref]$null)
        $fn = $ast.Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Stop-AppForUpgrade' }, $true)
        . ([scriptblock]::Create($fn.Extent.Text))
        $script:closeBeforeUpgrade = @{ 'EpicGames.EpicGamesLauncher' = @{ Processes = @('EpicGamesLauncher', 'EpicWebHelper'); Main = 'EpicGamesLauncher'; Arguments = '-silent' } }
    }
    It 'closes a running Epic launcher and returns how to start it again' {
        Mock Get-Process { @([pscustomobject]@{ ProcessName = 'EpicGamesLauncher'; Path = 'C:\Epic\EpicGamesLauncher.exe' }) }
        Mock Stop-Process { }
        Mock Start-Sleep { }
        $r = Stop-AppForUpgrade -Id 'EpicGames.EpicGamesLauncher'
        $r.Path | Should -Be 'C:\Epic\EpicGamesLauncher.exe'
        $r.Arguments | Should -Be '-silent'
        Should -Invoke Stop-Process -Times 1 -Exactly
    }
    It 'does nothing for other apps or when the app is not running' {
        Mock Get-Process { @() }
        Mock Stop-Process { }
        Stop-AppForUpgrade -Id 'EpicGames.EpicGamesLauncher' | Should -BeNullOrEmpty
        Stop-AppForUpgrade -Id 'Fixture.App' | Should -BeNullOrEmpty
        Should -Invoke Stop-Process -Times 0 -Exactly
    }
}
