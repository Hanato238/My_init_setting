# Pester 5 tests for the "既存を消して入れ直す" decisions in UpdaterCore.psm1 and Remove-OldSetup.ps1
# (OS-independent; runs on Linux pwsh too).
#   Invoke-Pester -Path windows/tests

BeforeAll {
    Import-Module "$PSScriptRoot/../updater/UpdaterCore.psm1" -Force
    function New-Expected([hashtable]$Lists) {
        $e = [ordered]@{}
        foreach ($k in 'winget', 'wingetUser', 'choco', 'local', 'npm', 'uv', 'cargo') { $e[$k] = @() }
        foreach ($k in $Lists.Keys) { $e[$k] = @($Lists[$k]) }
        return $e
    }
    function New-Installed([hashtable]$Lists) {
        $i = @{ winget = @(); choco = @(); npm = @(); uv = @(); cargo = @() }
        foreach ($k in $Lists.Keys) {
            $i[$k] = @($Lists[$k] | ForEach-Object {
                $parts = $_ -split '@@'
                $p = [ordered]@{ id = $parts[0]; version = '1.0' }
                if ($parts.Count -gt 1) { $p.source = $parts[1] }
                $p
            })
        }
        return $i
    }
    function New-Equivalents([string]$Json) { return , (ConvertFrom-PackageEquivalents ($Json | ConvertFrom-Json)) }
}

Describe 'ConvertFrom-WingetExport -IncludeSource' {
    It 'adds the source name only when asked' {
        $json = '{"Sources":[{"Packages":[{"PackageIdentifier":"Git.Git","Version":"2.47.0"}],"SourceDetails":{"Name":"winget"}},' +
                '{"Packages":[{"PackageIdentifier":"9N0DX20HK701","Version":"1.21"}],"SourceDetails":{"Name":"msstore"}}]}'
        $plain = ConvertFrom-WingetExport $json
        $plain[0].Contains('source') | Should -BeFalse
        $with = ConvertFrom-WingetExport $json -IncludeSource
        $with[0].source | Should -Be 'winget'
        $with[1].source | Should -Be 'msstore'
    }
}

Describe 'ConvertFrom-PackageEquivalents' {
    It 'reads groups and skips _comment keys' {
        $g = New-Equivalents '{"_comment":"x","groups":[{"_note":"y","winget":["Google.Chrome"],"choco":["googlechrome"]}]}'
        $g.Count | Should -Be 1
        $g[0].Count | Should -Be 2
        $g[0][1].Manager | Should -Be 'choco'
    }
    It 'rejects an unknown manager, a lone package and a package in two groups' {
        { New-Equivalents '{"groups":[{"scoop":["git"],"winget":["Git.Git"]}]}' } | Should -Throw '*unknown manager*'
        { New-Equivalents '{"groups":[{"winget":["Git.Git"]}]}' } | Should -Throw '*two or more*'
        { New-Equivalents '{"groups":[{"winget":["Git.Git"],"choco":["git"]},{"choco":["GIT"],"npm":["x"]}]}' } | Should -Throw '*more than one group*'
    }
    It 'parses the real fleet/packages/equivalents.json' {
        $data = Get-Content "$PSScriptRoot/../../fleet/packages/equivalents.json" -Raw -Encoding UTF8 | ConvertFrom-Json
        @(ConvertFrom-PackageEquivalents $data).Count | Should -BeGreaterThan 0
    }
}

Describe 'Get-PackageConflicts' {
    BeforeAll {
        $script:eq = New-Equivalents ('{"groups":[' +
            '{"winget":["Google.Chrome"],"choco":["googlechrome"]},' +
            '{"winget":["Git.Git"],"choco":["git","git.install"]},' +
            '{"choco":["vscode","vscode.install"],"winget":["Microsoft.VisualStudioCode"]},' +
            '{"winget":["Anthropic.ClaudeCode"],"npm":["@anthropic-ai/claude-code"]},' +
            '{"winget":["Microsoft.PowerToys"],"msstore":["XP89DCGQ3K6VLD"]},' +
            '{"choco":["jq"],"winget":["jqlang.jq"]}]}')
    }
    It 'flags a ledger winget app that choco installed, even though winget also lists it' {
        $r = Get-PackageConflicts -Expected (New-Expected @{ winget = 'Google.Chrome' }) `
            -Installed (New-Installed @{ winget = 'Google.Chrome'; choco = 'googlechrome' }) -Equivalents $eq
        $r.Conflicts.Count | Should -Be 1
        $r.Conflicts[0].Manager | Should -Be 'choco'
        $r.Conflicts[0].Id | Should -Be 'googlechrome'
        $r.Conflicts[0].LedgerManager | Should -Be 'winget'
        $r.Conflicts[0].LedgerId | Should -Be 'Google.Chrome'
    }
    It 'flags every installed choco package of the group, in table order' {
        $r = Get-PackageConflicts -Expected (New-Expected @{ winget = 'Git.Git' }) `
            -Installed (New-Installed @{ choco = 'git.install', 'git' }) -Equivalents $eq
        @($r.Conflicts | ForEach-Object { $_.Id }) | Should -Be @('git', 'git.install')
    }
    It 'flags a manual / other winget install of a ledger choco app while choco does not have it' {
        $r = Get-PackageConflicts -Expected (New-Expected @{ choco = 'vscode' }) `
            -Installed (New-Installed @{ winget = 'Microsoft.VisualStudioCode' }) -Equivalents $eq
        $r.Conflicts.Count | Should -Be 1
        $r.Conflicts[0].Manager | Should -Be 'winget'
    }
    It 'leaves a winget hit alone when choco (the ledger way) has the app: it is the same install' {
        $r = Get-PackageConflicts -Expected (New-Expected @{ choco = 'vscode' }) `
            -Installed (New-Installed @{ winget = 'Microsoft.VisualStudioCode'; choco = 'vscode', 'vscode.install' }) -Equivalents $eq
        $r.Conflicts.Count | Should -Be 0
        @($r.Skipped | ForEach-Object { $_.Id }) | Should -Be @('vscode.install', 'Microsoft.VisualStudioCode')
    }
    It 'matches a wingetUser ledger app against npm and a Store install against winget' {
        $r = Get-PackageConflicts -Expected (New-Expected @{ wingetUser = 'Anthropic.ClaudeCode'; winget = 'Microsoft.PowerToys' }) `
            -Installed (New-Installed @{ npm = '@anthropic-ai/claude-code'; winget = 'XP89DCGQ3K6VLD@@msstore' }) -Equivalents $eq
        @($r.Conflicts | ForEach-Object { "$($_.Manager)|$($_.Id)" }) | Should -Be @('msstore|XP89DCGQ3K6VLD', 'npm|@anthropic-ai/claude-code')
    }
    It 'never flags a package the ledger itself lists, nor anything without an equivalents entry' {
        $r = Get-PackageConflicts -Expected (New-Expected @{ winget = 'Google.Chrome'; choco = 'googlechrome', 'tree' }) `
            -Installed (New-Installed @{ choco = 'googlechrome', 'tree'; winget = 'Google.Chrome', 'Some.Other' }) -Equivalents $eq
        $r.Conflicts.Count | Should -Be 0
    }
    It 'matches IDs case-insensitively but only exactly' {
        $r = Get-PackageConflicts -Expected (New-Expected @{ choco = 'jq' }) `
            -Installed (New-Installed @{ winget = 'JQLANG.JQ', 'jqlang.jq.preview' }) -Equivalents $eq
        @($r.Conflicts | ForEach-Object { $_.Id }) | Should -Be @('JQLANG.JQ')
    }
    It 'returns nothing without an equivalents table' {
        $r = Get-PackageConflicts -Expected (New-Expected @{ winget = 'Google.Chrome' }) -Installed (New-Installed @{ choco = 'googlechrome' })
        $r.Conflicts.Count | Should -Be 0
    }
}

Describe 'Get-UnmanagedPackages' {
    BeforeAll {
        $script:eq = New-Equivalents '{"groups":[{"winget":["Google.Chrome"],"choco":["googlechrome"]},{"winget":["Foo.Bar"],"choco":["foobar"]}]}'
    }
    It 'lists packages the ledger does not name, sorted, and skips the ledger, its equivalents and protected ones' {
        $expected = New-Expected @{ winget = 'Google.Chrome'; choco = 'vscode'; npm = '@google/clasp' }
        $installed = New-Installed @{
            winget = 'Google.Chrome', 'Zoom.Zoom', 'Microsoft.VCRedist.2015+.x64', 'Microsoft.Edge', '9WZDNCRFJ3TJ@@msstore', 'Foo.Bar'
            choco  = 'googlechrome', 'vscode', 'vscode.install', 'chocolatey', 'chocolatey-core.extension', 'KB2919355', '7zip'
            npm    = '@google/clasp', 'npm', 'corepack', 'typescript'
            uv     = 'ruff'
            cargo  = 'ripgrep'
        }
        $r = Get-UnmanagedPackages -Expected $expected -Installed $installed -Equivalents $eq
        @($r | ForEach-Object { "$($_.Manager)|$($_.Id)" }) | Should -Be @(
            'cargo|ripgrep', 'choco|7zip', 'npm|typescript', 'uv|ruff', 'winget|Foo.Bar', 'winget|Zoom.Zoom')
    }
    It 'takes its own protected list' {
        $r = Get-UnmanagedPackages -Expected (New-Expected @{}) -Installed (New-Installed @{ winget = 'Zoom.Zoom', 'Microsoft.Edge' }) `
            -Protected @{ winget = @('Zoom.*') }
        @($r | ForEach-Object { $_.Id }) | Should -Be @('Microsoft.Edge')
    }
    It 'returns an empty array for an empty inventory' {
        $r = Get-UnmanagedPackages -Expected (New-Expected @{}) -Installed (New-Installed @{})
        , $r | Should -BeOfType [object[]]
        $r.Count | Should -Be 0
    }
}

Describe 'Get-OldSetupPlan' {
    BeforeAll {
        $script:root = 'C:\ProgramData\PCManagement'
        $script:sha = 'a' * 40
    }
    It 'removes the updater tasks (registered again right after) and unknown tasks, keeping FleetServer on the server host' {
        $p = Get-OldSetupPlan -DataRoot $root -IsServerHost $true -Tasks 'MachineUpdate', 'UserUpdate', 'FleetServer', 'OldTask'
        @($p | ForEach-Object { $_.Target }) | Should -Be @('MachineUpdate', 'UserUpdate', 'OldTask')
        @($p | Where-Object { $_.Kind -ne 'task' }).Count | Should -Be 0
    }
    It 'removes FleetServer on a PC that is not the server host' {
        $p = Get-OldSetupPlan -DataRoot $root -Tasks 'FleetServer'
        $p[0].Target | Should -Be 'FleetServer'
    }
    It 'keeps the current bin\ files, the applied snapshot and the operating data' {
        $p = Get-OldSetupPlan -DataRoot $root -AppliedSha $sha `
            -BinItems 'Invoke-MachineUpdate.ps1', 'Invoke-UserUpdate.ps1', 'Register-Updater.ps1', 'UpdaterCore.psm1', 'Start-FleetServer.ps1', 'www', 'Old.ps1' `
            -RepoItems $sha, ('b' * 40) `
            -DataItems 'bin', 'repo', 'logs', 'outbox', 'server', 'config.json', 'state.json', 'update.lock', 'force-next-run', 'tmp', 'winget-export.json'
        $targets = @($p | ForEach-Object { ($_.Target -split '[\\/]')[-1] })
        $targets | Should -Be @('Start-FleetServer.ps1', 'www', 'Old.ps1', ('b' * 40), 'tmp', 'winget-export.json')
    }
    It 'keeps the server files in bin\ on the server host' {
        $p = Get-OldSetupPlan -DataRoot $root -IsServerHost $true -BinItems 'Start-FleetServer.ps1', 'FleetServerCore.psm1', 'Register-FleetServer.ps1', 'www'
        $p.Count | Should -Be 0
    }
    It 'removes every snapshot when nothing is applied yet' {
        $p = Get-OldSetupPlan -DataRoot $root -RepoItems $sha
        $p.Count | Should -Be 1
    }
    It 'removes old Start-Setup leftovers but never the copy the setup runs from' {
        $p = Get-OldSetupPlan -DataRoot $root -RepoRoot 'C:\Users\me\AppData\Local\Temp\My_init_setting' `
            -LegacyPaths 'C:\Users\me\AppData\Local\MyInitSetting\install-profile.txt', 'C:\Users\me\AppData\Local\Temp\My_init_setting'
        @($p | ForEach-Object { $_.Target }) | Should -Be @('C:\Users\me\AppData\Local\MyInitSetting\install-profile.txt')
    }
    It 'does not remove a snapshot the setup runs from' {
        $p = Get-OldSetupPlan -DataRoot $root -RepoItems ('b' * 40) -RepoRoot "$root\repo\$('b' * 40)"
        $p.Count | Should -Be 0
    }
    It 'returns an empty array when there is nothing' {
        $p = Get-OldSetupPlan -DataRoot $root
        , $p | Should -BeOfType [object[]]
        $p.Count | Should -Be 0
    }
}

Describe 'Test-PathWithin' {
    It 'compares case-insensitively and only on folder boundaries' {
        Test-PathWithin 'C:\A\B\c' 'c:\a\b' | Should -BeTrue
        Test-PathWithin 'C:\A\B\' 'C:\A\B' | Should -BeTrue
        Test-PathWithin 'C:\A\Bc' 'C:\A\B' | Should -BeFalse
        Test-PathWithin '' 'C:\A' | Should -BeFalse
    }
}

Describe 'Get-UninstallCommand / ConvertFrom-PackageRef' {
    It 'builds the uninstall command of each manager' {
        (Get-UninstallCommand 'winget' 'Google.Chrome').Arguments | Should -Be @('uninstall', '-e', '--id', 'Google.Chrome', '--silent', '--accept-source-agreements')
        (Get-UninstallCommand 'msstore' 'XP89DCGQ3K6VLD').Arguments | Should -Contain 'msstore'
        (Get-UninstallCommand 'local' 'bartender').Exe | Should -Be 'choco'
        (Get-UninstallCommand 'npm' '@anthropic-ai/claude-code').Arguments | Should -Be @('uninstall', '-g', '@anthropic-ai/claude-code')
        (Get-UninstallCommand 'uv' 'ruff').Arguments | Should -Be @('tool', 'uninstall', 'ruff')
        (Get-UninstallCommand 'cargo' 'ripgrep').Exe | Should -Be 'cargo'
    }
    It 'rejects unknown managers and IDs that are not a single plain argument' {
        { Get-UninstallCommand 'scoop' 'git' } | Should -Throw '*unknown manager*'
        { Get-UninstallCommand 'choco' 'git -y --force' } | Should -Throw '*invalid package id*'
        { Get-UninstallCommand 'choco' '--all' } | Should -Throw '*invalid package id*'
        { Get-UninstallCommand 'npm' "a`nb" } | Should -Throw '*invalid package id*'
    }
    It 'parses manager|id' {
        $r = ConvertFrom-PackageRef 'npm|@google/clasp'
        $r.Manager | Should -Be 'npm'
        $r.Id | Should -Be '@google/clasp'
        { ConvertFrom-PackageRef 'nopipe' } | Should -Throw '*manager|id*'
    }
}

Describe 'Remove-OldSetup.ps1 (-ListOnly / -DryRun, no changes)' {
    BeforeAll {
        $script:scriptPath = "$PSScriptRoot/../updater/Remove-OldSetup.ps1"
        $script:data = Join-Path $TestDrive 'PCManagement'
        foreach ($d in 'bin', ('repo/' + ('b' * 40)), 'logs', 'outbox', 'tmp') { New-Item -ItemType Directory -Force -Path (Join-Path $data $d) | Out-Null }
        foreach ($f in 'bin/UpdaterCore.psm1', 'bin/Old.ps1', 'config.json', 'logs/update-20261201.log') { Set-Content -Path (Join-Path $data $f) -Value 'x' }
    }
    It 'lists what -SetupFiles would remove' {
        $p = @(& $scriptPath -SetupFiles -ListOnly -DataRoot $data)
        @($p | ForEach-Object { ($_.Target -split '[\\/]')[-1] }) | Should -Be @('Old.ps1', ('b' * 40), 'tmp')
    }
    It 'changes nothing under -DryRun and reports failures=0' {
        $out = & $scriptPath -SetupFiles -Uninstall 'choco|googlechrome', 'npm|typescript' -DryRun -DataRoot $data 6>&1 | ForEach-Object { "$_" }
        ($out -join "`n") | Should -Match 'DRY RUN\] Uninstall googlechrome \(choco\): choco uninstall googlechrome -y'
        ($out -join "`n") | Should -Match 'failures=0'
        Test-Path (Join-Path $data 'bin/Old.ps1') | Should -BeTrue
        Test-Path (Join-Path $data 'tmp') | Should -BeTrue
    }
    It 'counts an invalid package as a failure' {
        $out = & $scriptPath -Uninstall 'choco|bad id' -DryRun -DataRoot $data *>&1 | ForEach-Object { "$_" }
        ($out -join "`n") | Should -Match 'failures=1'
    }
}
