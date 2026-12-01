# Pester 5 tests for Get-SetupStatus (the status lines of Show-SetupWindow.ps1).
#   Invoke-Pester -Path windows/updater/tests

BeforeAll {
    Import-Module "$PSScriptRoot/../UpdaterCore.psm1" -Force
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
