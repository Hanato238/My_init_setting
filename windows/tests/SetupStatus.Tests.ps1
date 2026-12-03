# Pester 5 tests for Get-SetupStatus (the status lines of Show-SetupWindow.ps1).
#   Invoke-Pester -Path windows/tests

BeforeAll {
    Import-Module "$PSScriptRoot/../updater/UpdaterCore.psm1" -Force
    $script:hosts = '{ "WSB3-REMOTE": { "role": "remote", "ring": "main", "tags": [] }, "LEND-01": { "role": "lending", "ring": "release", "tags": ["bartender"] } }' |
        ConvertFrom-Json
    $script:sha = '7e12aa5347808e39e71d9955bc035bb86466aa04'
    $script:state = '{ "appliedSha": "7e12aa5347808e39e71d9955bc035bb86466aa04", "lastFullApplyAt": "2026-12-01T00:58:00+09:00", "role": "remote", "ring": "main", "tags": [] }' |
        ConvertFrom-Json
    function Get-Levels($Status) { return @($Status.Lines | ForEach-Object { $_.Level }) }
    function Get-Text($Status) { return (@($Status.Lines | ForEach-Object { $_.Text }) -join "`n") }
}

Describe 'Get-SetupStatus' {
    It 'shows an unregistered host as an error' {
        $s = Get-SetupStatus -HostName 'NEW-PC' -Hosts $hosts
        $s.Registered | Should -BeFalse
        $s.Lines[0].Level | Should -Be 'error'
        $s.Lines[0].Text | Should -Match '未登録'
    }

    It 'shows a ledger that could not be read as an error' {
        $s = Get-SetupStatus -HostName 'WSB3-REMOTE' -HostsError 'file not found'
        $s.Registered | Should -BeFalse
        $s.Lines[0].Level | Should -Be 'error'
        $s.Lines[0].Text | Should -Match 'file not found'
    }

    It 'shows role, ring and tags of a registered host (case-insensitive name)' {
        $s = Get-SetupStatus -HostName 'lend-01' -Hosts $hosts
        $s.Registered | Should -BeTrue
        $s.Lines[0].Level | Should -Be 'ok'
        $s.Lines[0].Text | Should -Match 'lending'
        $s.Lines[0].Text | Should -Match 'bartender'
    }

    It 'shows a new PC: nothing applied, task not registered, not busy' {
        $s = Get-SetupStatus -HostName 'WSB3-REMOTE' -Hosts $hosts
        $s.Busy | Should -BeFalse
        $text = Get-Text $s
        $text | Should -Match 'まだありません'
        $text | Should -Match 'タスク: 未登録'
    }

    It 'shows the applied commit and a successful last run' {
        $task = @{ State = 'Ready'; LastRunTime = [datetime]'2026-12-01T00:58:00'; LastTaskResult = 0 }
        $s = Get-SetupStatus -HostName 'WSB3-REMOTE' -Hosts $hosts -State $state -Task $task -LocalHead $sha
        $s.Busy | Should -BeFalse
        Get-Levels $s | Should -Not -Contain 'error'
        $text = Get-Text $s
        $text | Should -Match '適用済み: 7e12aa5'
        $text | Should -Match '手元のコピー: 7e12aa5'
        $text | Should -Match '前回 2026-12-01 00:58 成功'
    }

    It 'is busy while the task runs' {
        $task = @{ State = 'Running'; LastRunTime = [datetime]'2026-12-01T00:28:00'; LastTaskResult = 0x41301 }
        $s = Get-SetupStatus -HostName 'WSB3-REMOTE' -Hosts $hosts -State $state -Task $task
        $s.Busy | Should -BeTrue
        Get-Text $s | Should -Match '実行中'
    }

    It 'is busy while a machine stage started by hand holds the lock' {
        $task = @{ State = 'Ready'; LastRunTime = [datetime]'2026-12-01T00:58:00'; LastTaskResult = 0 }
        $s = Get-SetupStatus -HostName 'WSB3-REMOTE' -Hosts $hosts -State $state -Task $task -Locked $true
        $s.Busy | Should -BeTrue
    }

    It 'shows a failed last run as an error with the code in hex' {
        $task = @{ State = 'Ready'; LastRunTime = [datetime]'2026-12-01T00:58:00'; LastTaskResult = 1 }
        $s = Get-SetupStatus -HostName 'WSB3-REMOTE' -Hosts $hosts -State $state -Task $task
        Get-Levels $s | Should -Contain 'error'
        Get-Text $s | Should -Match '失敗（終了コード 0x1）'
    }

    It 'shows a registered task that never ran' {
        $task = @{ State = 'Ready'; LastRunTime = [datetime]'1999-11-30'; LastTaskResult = 0x41303 }
        $s = Get-SetupStatus -HostName 'WSB3-REMOTE' -Hosts $hosts -Task $task
        Get-Text $s | Should -Match 'まだ一度も動いていません'
    }
}

Describe 'App installation status helpers' {
    It 'parses npm ls -g --depth=0 --json' {
        $json = '{"dependencies":{"@anthropic-ai/sdk":{"version":"0.39.0"},"@google/clasp":{"version":"2.4.2"}}}'
        $list = ConvertFrom-NpmList $json
        $list.Count | Should -Be 2
        ($list | Where-Object { $_.id -eq '@anthropic-ai/sdk' }).version | Should -Be '0.39.0'
        , (ConvertFrom-NpmList '') | Should -BeOfType [object[]]
        (ConvertFrom-NpmList 'not json').Count | Should -Be 0
    }

    It 'parses uv tool list and cargo install --list' {
        $uv = ConvertFrom-UvToolList @('notebooklm-mcp-cli v0.16.10', '- nlm', '- notebooklm-mcp', '')
        $uv.Count | Should -Be 1
        $uv[0].id | Should -Be 'notebooklm-mcp-cli'
        $uv[0].version | Should -Be '0.16.10'

        $cargo = ConvertFrom-CargoInstallList @('ripgrep v14.1.0:', '    rg.exe')
        $cargo.Count | Should -Be 1
        $cargo[0].id | Should -Be 'ripgrep'
        $cargo[0].version | Should -Be '14.1.0'
    }

    It 'merges expected packages for a role and tags' {
        $pkgDir = Join-Path $PSScriptRoot '..\..\fleet\packages'
        $exp = Get-ExpectedPackages -PackagesDir $pkgDir -Role 'private' -Tags @('bartender')
        $exp.wingetUser | Should -Contain 'AuthorSoftware.NVMWindows'
        $exp.wingetUser | Should -Contain 'Anthropic.ClaudeCode'
        $exp.wingetUser | Should -Contain 'Beeper.Beeper'
        $exp.choco | Should -Not -Contain 'nvm'
        $exp.npm | Should -Not -Contain '@anthropic-ai/claude-code'
        $exp.local | Should -Contain 'bartender'
    }

    It 'matches installed packages case-insensitively and marks missing tool managers' {
        $expected = @{
            winget     = @('Google.Chrome')
            wingetUser = @('AuthorSoftware.NVMWindows', 'Anthropic.ClaudeCode')
            choco      = @('uv')
            local      = @('bartender')
            npm        = @('@google/clasp')
            uv         = @('notebooklm-mcp-cli')
            cargo      = @()
        }
        $installed = @{
            winget = @(@{ id = 'google.chrome'; version = '130.0' }, @{ id = 'AuthorSoftware.NVMWindows'; version = '2.0.1' })
            choco  = @(@{ id = 'uv'; version = '0.13.10' })
            npm    = @()
            uv     = @(@{ id = 'notebooklm-mcp-cli'; version = '0.16.10' })
            cargo  = @()
        }
        $res = Get-AppInstallStatus -Expected $expected -Installed $installed -ToolAvailable @{ npm = $false }
        $res.Total | Should -Be 7
        $res.Installed | Should -Be 4
        $res.Missing | Should -Be 3
        ($res.Items | Where-Object { $_.Id -eq 'Google.Chrome' }).Installed | Should -BeTrue
        ($res.Items | Where-Object { $_.Id -eq 'Anthropic.ClaudeCode' }).Installed | Should -BeFalse
        ($res.Items | Where-Object { $_.Id -eq 'bartender' }).Installed | Should -BeFalse
        ($res.Items | Where-Object { $_.Id -eq '@google/clasp' }).Note | Should -Be 'npm 未導入'
    }
}

Describe 'Tailscale login helpers' {
    It 'selects interactive mode for private and unattended-authkey for remote/lending' {
        Get-TailscaleLoginMode 'private' | Should -Be 'interactive'
        Get-TailscaleLoginMode 'remote'  | Should -Be 'unattended-authkey'
        Get-TailscaleLoginMode 'lending' | Should -Be 'unattended-authkey'
        { Get-TailscaleLoginMode 'unknown' } | Should -Throw '*Unknown role*'
    }

    It 'maps non-private roles to TAILSCALE_AUTHKEY_<ROLE>' {
        Get-TailscaleAuthKeyEnvName 'private' | Should -BeNullOrEmpty
        Get-TailscaleAuthKeyEnvName 'remote'  | Should -Be 'TAILSCALE_AUTHKEY_REMOTE'
        Get-TailscaleAuthKeyEnvName 'lending' | Should -Be 'TAILSCALE_AUTHKEY_LENDING'
    }

    It 'builds tailscale up args per role' {
        $p = Get-TailscaleUpArgs -Role 'private'
        $p | Should -Be @('up')

        $r = Get-TailscaleUpArgs -Role 'remote' -AuthKeyFile 'C:\tmp\ts.key'
        $r | Should -Be @('up', '--unattended', '--auth-key=file:C:\tmp\ts.key')

        { Get-TailscaleUpArgs -Role 'lending' } | Should -Throw '*AuthKeyFile is required*'
    }
}
