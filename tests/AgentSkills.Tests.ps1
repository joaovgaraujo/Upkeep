BeforeAll {
    $repoRoot = Split-Path $PSScriptRoot -Parent
    $windowsPowerShell = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"

    # A source repo with one skill folder, as a local git repository.
    function New-SkillRepo {
        param([string]$Dir, [string]$Body = 'v1')
        # CI stops on any stderr line; git's line-ending warning is one.
        $ErrorActionPreference = 'Continue'
        New-Item "$Dir\my-skill" -ItemType Directory -Force | Out-Null
        "---`nname: my-skill`ndescription: test`n---`n$Body" | Set-Content "$Dir\my-skill\SKILL.md"
        git -C $Dir -c core.autocrlf=false init -q -b main 2>&1 | Out-Null
        git -C $Dir -c core.autocrlf=false add -A 2>&1 | Out-Null
        git -C $Dir -c core.autocrlf=false -c user.name=t -c user.email=t@t commit -q -m init 2>&1 | Out-Null
    }
    function Update-SkillRepo {
        param([string]$Dir, [string]$Body)
        $ErrorActionPreference = 'Continue'
        "---`nname: my-skill`ndescription: test`n---`n$Body" | Set-Content "$Dir\my-skill\SKILL.md"
        git -C $Dir -c core.autocrlf=false -c user.name=t -c user.email=t@t commit -q -am update 2>&1 | Out-Null
    }
    # Runs the step with -File in Windows PowerShell 5.1, as the engine does,
    # against scratch skills/settings/state folders. -AsUser: CI is elevated.
    function Invoke-Skills {
        param([string]$Case, [string]$Settings, [string]$Extra = '')
        $Settings | Set-Content "$Case\settings.json"
        '{}' | Set-Content "$Case\catalog.json"
        $old = $env:LOCALAPPDATA
        $oldPath = $env:Path
        try {
            $env:LOCALAPPDATA = "$Case\local"
            # Never the real skills CLI: a fake npx whose audit blocks "flagged".
            New-Item "$Case\bin" -ItemType Directory -Force | Out-Null
            Set-Content "$Case\bin\npx.cmd" -Encoding Ascii -Value @(
                '@echo off', 'echo %*>>"%~dp0calls.txt"'
                'if exist "%~dp0fail" (echo Failed to check skills from someone/skills& exit /b 1)'
                'echo %* | findstr /c:"flagged" >nul && goto blocked'
                'echo   Updated other', 'exit /b 0', ':blocked'
                'echo Error: [SKILLS_AUDIT_BLOCKED] Blocked due to critical security audit findings on skills.sh: flagged 1>&2'
                'echo fix: Review the findings at https://skills.sh/someone/skills/flagged. Re-run with --bypass-audit to proceed anyway. 1>&2'
                'exit /b 1')
            Copy-Item "$Case\bin\npx.cmd" "$Case\bin\skills.cmd"
            $env:Path = "$Case\bin;$env:Path"
            $out = & $windowsPowerShell -NoProfile -ExecutionPolicy Bypass -File "$repoRoot\steps\Update-AgentSkills.ps1" -AsUser `
                -SettingsPath "$Case\settings.json" -CatalogPath "$Case\catalog.json" -SkillsDir "$Case\skills" -AgentsLockPath "$Case\skill-lock.json" $Extra 2>&1 | Out-String
            $code = $LASTEXITCODE
        } finally { $env:LOCALAPPDATA = $old; $env:Path = $oldPath }
        [pscustomobject]@{ Code = $code; Output = $out }
    }
}

Describe 'Agent skills synced from a git repository' {
    BeforeEach {
        $case = Join-Path $TestDrive ([guid]::NewGuid().ToString())
        New-Item "$case\skills" -ItemType Directory -Force | Out-Null
        New-SkillRepo "$case\src"
        $url = 'file:///' + ("$case\src" -replace '\\', '/')
        $settings = '{"AgentSkillRepos":["' + $url + '"]}'
    }
    It 'installs a skill from the repo when it is missing' {
        $r = Invoke-Skills $case $settings
        $r.Code | Should -Be 0
        $r.Output | Should -Match 'my-skill: installed from'
        Get-Content "$case\skills\my-skill\SKILL.md" -Raw | Should -Match 'v1'
    }
    It 'updates from its own process when a network drive holds up the normal user''s PowerShell' {
        # A copy of the step whose Deelevate.ps1 says: elevated, and the
        # normal-user helper reports the dead-drive probe.
        $steps = Join-Path $case 'steps'
        New-Item $steps -ItemType Directory | Out-Null
        Copy-Item "$repoRoot\steps\Update-AgentSkills.ps1", "$repoRoot\steps\Deelevate.ps1" $steps
        Add-Content "$steps\Deelevate.ps1" @'
function Test-Elevated { $true }
function Invoke-Deelevated { [pscustomobject]@{ Status = 'Unavailable'; Reason = 'UserPowerShell'; ExitCode = 1; Output = 'Windows PowerShell does not start for your normal Windows user within 20 seconds.' } }
'@
        $settings | Set-Content "$case\settings.json"
        '{}' | Set-Content "$case\catalog.json"
        $old = $env:LOCALAPPDATA
        try {
            $env:LOCALAPPDATA = "$case\local"
            $out = & $windowsPowerShell -NoProfile -ExecutionPolicy Bypass -File "$steps\Update-AgentSkills.ps1" `
                -SettingsPath "$case\settings.json" -CatalogPath "$case\catalog.json" -SkillsDir "$case\skills" -AgentsLockPath "$case\skill-lock.json" 2>&1 | Out-String
            $code = $LASTEXITCODE
        } finally { $env:LOCALAPPDATA = $old }
        $code | Should -Be 0
        $out | Should -Match "Updating from the engine's own process instead"
        $out | Should -Match 'my-skill: installed from'
        Get-Content "$case\skills\my-skill\SKILL.md" -Raw | Should -Match 'v1'
    }
    It 'updates an unedited skill when the repo changes' {
        (Invoke-Skills $case $settings).Code | Should -Be 0
        Update-SkillRepo "$case\src" 'v2'
        $r = Invoke-Skills $case $settings
        $r.Code | Should -Be 0
        $r.Output | Should -Match 'my-skill: updated from'
        Get-Content "$case\skills\my-skill\SKILL.md" -Raw | Should -Match 'v2'
    }
    It 'leaves a locally edited skill alone and lists it' {
        (Invoke-Skills $case $settings).Code | Should -Be 0
        Add-Content "$case\skills\my-skill\SKILL.md" 'my local edit'
        Update-SkillRepo "$case\src" 'v2'
        $r = Invoke-Skills $case $settings
        $r.Code | Should -Be 3
        Get-Content "$case\skills\my-skill\SKILL.md" -Raw | Should -Match 'my local edit'
        $report = Get-Content "$case\local\Upkeep\Reports\manual-updates-skills.json" -Raw | ConvertFrom-Json
        $report.Reason | Should -Match 'edited here'
    }
    It 'backs up a hand-copied skill the first time it takes it over' {
        New-Item "$case\skills\my-skill" -ItemType Directory -Force | Out-Null
        "---`nname: my-skill`n---`nold hand copy" | Set-Content "$case\skills\my-skill\SKILL.md"
        $r = Invoke-Skills $case $settings
        $r.Code | Should -Be 0
        $r.Output | Should -Match 'first update from there; old copy'
        @(Get-ChildItem "$case\local\Upkeep\Backups\skills" -Directory).Count | Should -Be 1
    }
    It 'does not touch a skill set to keep' {
        (Invoke-Skills $case $settings).Code | Should -Be 0
        Update-SkillRepo "$case\src" 'v2'
        $keep = $settings.TrimEnd('}') + ',"AgentSkillKeep":["my-skill"]}'
        $r = Invoke-Skills $case $keep
        $r.Output | Should -Match 'kept as is'
        Get-Content "$case\skills\my-skill\SKILL.md" -Raw | Should -Match 'v1'
    }
    It 'updates the other skills when the skills CLI blocks one, and never bypasses the audit' {
        foreach ($n in 'flagged', 'other') {
            New-Item "$case\skills\$n" -ItemType Directory -Force | Out-Null
            "---`nname: $n`n---`nx" | Set-Content "$case\skills\$n\SKILL.md"
        }
        '{"version":3,"skills":{"flagged":{"source":"someone/skills"},"other":{"source":"someone/skills"}}}' | Set-Content "$case\skill-lock.json"
        $r = Invoke-Skills $case '{}'
        $r.Code | Should -Be 3
        $r.Output | Should -Match 'other: updated \(skills CLI'
        $r.Output | Should -Match 'flagged: needs attention'
        $calls = @(Get-Content "$case\bin\calls.txt")
        $calls.Count | Should -Be 2
        $calls[1] | Should -Not -Match 'flagged'
        "$calls" | Should -Not -Match 'bypass|update.*(--yes|-y\b)'
        $report = Get-Content "$case\local\Upkeep\Reports\manual-updates-skills.json" -Raw | ConvertFrom-Json
        $report.Id | Should -Be 'flagged'
        $report.Fix | Should -Match 'https://skills.sh/someone/skills/flagged\.'
    }
    It 'reports a skills CLI failure as an error' {
        New-Item "$case\bin" -ItemType Directory -Force | Out-Null
        Set-Content "$case\bin\fail" ''
        '{"version":3,"skills":{"other":{"source":"someone/skills"}}}' | Set-Content "$case\skill-lock.json"
        $r = Invoke-Skills $case '{}'
        $r.Code | Should -Be 1
        $r.Output | Should -Match 'did not update everything \(exit 1\): Failed to check skills'
    }
    It 'leaves a skill the skills CLI tracks to it, and fixes its lock entry' {
        New-Item "$case\skills\other" -ItemType Directory -Force | Out-Null
        "---`nname: other`n---`nx" | Set-Content "$case\skills\other\SKILL.md"
        '{"version":3,"skills":{"engineering/other":{"source":"someone/skills","sourceType":"github","skillPath":"skills/engineering/other/SKILL.md"}}}' |
            Set-Content "$case\skill-lock.json"
        $r = Invoke-Skills $case '{}'
        $r.Code | Should -Be 0
        $r.Output | Should -Match 'Renamed 1 entry .*: other\.'
        $r.Output | Should -Match 'other: updated \(skills CLI, someone/skills\)'
        $r.Output | Should -Not -Match 'other: no source set'
        $bytes = [IO.File]::ReadAllBytes("$case\skill-lock.json")
        $bytes[0] | Should -Be ([byte][char]'{')
        $lock = Get-Content "$case\skill-lock.json" -Raw | ConvertFrom-Json
        $lock.skills.other.skillPath | Should -Be 'skills/engineering/other/SKILL.md'
        $lock.skills.PSObject.Properties.Name | Should -Not -Contain 'engineering/other'
        $lock.version | Should -Be 3
    }
    It 'lists skills and their source as JSON without changing anything' {
        (Invoke-Skills $case $settings).Code | Should -Be 0
        $src = '{"AgentSkillSources":{"my-skill":{"type":"git","url":"https://example.org/me/skills.git","path":"my-skill"}},"AgentSkillKeep":["my-skill"]}'
        $r = Invoke-Skills $case $src '-Detect'
        $r.Code | Should -Be 0
        $json = @($r.Output | ConvertFrom-Json)
        $json[0].Name | Should -Be 'my-skill'
        $json[0].Source | Should -Be 'example.org/me/skills/my-skill'
        $json[0].Keep | Should -BeTrue
    }
}

Describe 'G HUB updater step' {
    It 'skips when G HUB is not installed' {
        $out = & $windowsPowerShell -NoProfile -ExecutionPolicy Bypass -File "$repoRoot\steps\Update-GHub.ps1" -ServiceName 'Upkeep_NoSuchService_Test' 2>&1 | Out-String
        $LASTEXITCODE | Should -Be 2
        $out | Should -Match 'not installed'
    }
}

Describe 'GitHub calls in the skills step have a time limit' {
    BeforeAll {
        $ast = [Management.Automation.Language.Parser]::ParseFile("$repoRoot\steps\Update-AgentSkills.ps1", [ref]$null, [ref]$null)
        $fn = $ast.Find({ $args[0] -is [Management.Automation.Language.FunctionDefinitionAst] -and $args[0].Name -eq 'Invoke-Gh' }, $true)
        # A gh.cmd that answers, fails or hangs, run in Windows PowerShell 5.1.
        $bin = Join-Path $TestDrive 'bin'; New-Item $bin -ItemType Directory | Out-Null
        Set-Content "$bin\gh.cmd" '@echo off', 'if "%1"=="hang" ping -n 60 127.0.0.1 >nul', 'if "%1"=="fail" (echo rate limit 1>&2 & exit /b 1)', 'echo got %*' -Encoding Ascii
        function Invoke-FakeGh([string]$Call) {
            Set-Content "$TestDrive\gh.ps1" "`$env:Path = '$bin;' + `$env:Path`n$($fn.Extent.Text)`n`$r = $Call; ConvertTo-Json `$r" -Encoding UTF8
            & $windowsPowerShell -NoProfile -ExecutionPolicy Bypass -File "$TestDrive\gh.ps1" | Out-String | ConvertFrom-Json
        }
    }
    It 'returns the answer' {
        $r = Invoke-FakeGh "Invoke-Gh @('skill', 'search', 'x')"
        $r.ExitCode | Should -Be 0
        $r.Output | Should -Match 'got skill search x'
    }
    It 'returns a failure with its reason' {
        $r = Invoke-FakeGh "Invoke-Gh @('fail')"
        $r.ExitCode | Should -Be 1
        $r.Error | Should -Match 'rate limit'
    }
    It 'stops a call that never answers' {
        $watch = [Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-FakeGh "Invoke-Gh @('hang') -TimeoutSec 2"
        $watch.Elapsed.TotalSeconds | Should -BeLessThan 30
        $r.ExitCode | Should -Be 124
        $r.Error | Should -Match 'no answer from GitHub in 2 seconds'
    }
    It 'is the only way the step calls gh' {
        Get-Content "$repoRoot\steps\Update-AgentSkills.ps1" -Raw | Should -Not -Match '& gh '
    }
}

Describe 'Programs the agent skills step runs' {
    It 'get no console input, so a question cannot wait for an answer' {
        # In a window of its own: a test host without a console would pass anyway.
        $script = Join-Path $TestDrive 'input.ps1'
        @"
`$ast = [Management.Automation.Language.Parser]::ParseFile('$repoRoot\steps\Update-AgentSkills.ps1', [ref]`$null, [ref]`$null)
`$f = `$ast.Find({ param(`$n) `$n -is [Management.Automation.Language.FunctionDefinitionAst] -and `$n.Name -eq 'Invoke-Gh' }, `$true)
. ([scriptblock]::Create(`$f.Extent.Text))
`$r = Invoke-Gh @('-NoProfile', '-Command', '[Console]::IsInputRedirected') -Program powershell.exe
"own=`$([Console]::IsInputRedirected) child=`$("`$(`$r.Output)".Trim())" | Set-Content '$TestDrive\input.txt'
"@ | Set-Content $script
        Start-Process $windowsPowerShell -WindowStyle Hidden -Wait -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$script`""
        Get-Content "$TestDrive\input.txt" | Should -Be 'own=False child=True'
    }
}
