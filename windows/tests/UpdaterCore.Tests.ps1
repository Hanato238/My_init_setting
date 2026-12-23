# Pester 5 tests for UpdaterCore.psm1 (OS-independent; runs on Linux pwsh too).
#   Invoke-Pester -Path windows/tests

BeforeAll {
    Import-Module "$PSScriptRoot/../updater/UpdaterCore.psm1" -Force
    $script:now = [datetime]'2026-11-29T12:00:00'
    $script:shaA = 'a' * 40
    $script:shaB = 'b' * 40
    $script:entry = @{ Role = 'private'; Ring = 'main'; Tags = @() }
    function New-State([string]$Sha, [datetime]$At, [string]$Role = 'private', [string]$Ring = 'main', $Tags = @()) {
        # Round-trip through JSON so the test sees what Read-UpdaterState returns.
        return ([ordered]@{ appliedSha = $Sha; lastFullApplyAt = (Format-IsoTime $At); role = $Role; ring = $Ring; tags = @($Tags) } |
            ConvertTo-Json | ConvertFrom-Json)
    }
}

Describe 'Get-FleetUrl' {
    It 'builds the GitHub URLs from the one repository setting' {
        Get-FleetUrl Hosts | Should -Be 'https://raw.githubusercontent.com/Hanato238/My_init_setting/main/fleet/hosts.json'
        Get-FleetUrl Server | Should -Be 'https://raw.githubusercontent.com/Hanato238/My_init_setting/main/fleet/server.json'
        Get-FleetUrl Branch -Ref release | Should -Be 'https://api.github.com/repos/Hanato238/My_init_setting/branches/release'
        Get-FleetUrl Zip -Ref $shaA | Should -Be "https://github.com/Hanato238/My_init_setting/archive/$shaA.zip"
        Get-ZipRootName $shaA | Should -Be "My_init_setting-$shaA"
    }
    It 'accepts only full lowercase SHAs' {
        Test-CommitSha $shaA | Should -BeTrue
        Test-CommitSha 'abc' | Should -BeFalse
        Test-CommitSha ('..\' + $shaA) | Should -BeFalse
    }
}

Describe 'Get-HostEntry' {
    BeforeAll {
        $script:hosts = Get-Content "$PSScriptRoot/../../fleet/hosts.json" -Raw | ConvertFrom-Json
    }
    It 'returns role / ring / tags of a registered host' {
        $e = Get-HostEntry -Hosts $hosts -HostName 'LEND-01'
        $e.Role | Should -Be 'lending'
        $e.Ring | Should -Be 'release'
        # A one-element tags array must stay an array.
        , $e.Tags | Should -BeOfType [object[]]
        $e.Tags | Should -Be @('bartender')
    }
    It 'matches the host name case-insensitively' {
        (Get-HostEntry -Hosts $hosts -HostName 'prv-01').Role | Should -Be 'private'
    }
    It 'returns $null for an unregistered host' {
        Get-HostEntry -Hosts $hosts -HostName 'UNKNOWN-99' | Should -BeNullOrEmpty
    }
    It 'rejects a malformed entry' {
        $bad = '{"X-01":{"role":"admin","ring":"main","tags":[]}}' | ConvertFrom-Json
        { Get-HostEntry -Hosts $bad -HostName 'X-01' } | Should -Throw '*invalid role*'
        $bad = '{"X-01":{"role":"private","ring":"main?x=1","tags":[]}}' | ConvertFrom-Json
        { Get-HostEntry -Hosts $bad -HostName 'X-01' } | Should -Throw '*invalid ring*'
    }
}

Describe 'Test-ApplyNeeded' {
    It 'does not apply when the SHA is the same and less than 24 hours passed' {
        $r = Test-ApplyNeeded -State (New-State $shaA $now.AddHours(-23)) -RemoteSha $shaA -Now $now -Entry $entry
        $r.Apply | Should -BeFalse
        $r.Reason | Should -Be 'up-to-date'
    }
    It 'applies when the SHA changed' {
        $r = Test-ApplyNeeded -State (New-State $shaA $now.AddMinutes(-5)) -RemoteSha $shaB -Now $now -Entry $entry
        $r.Apply | Should -BeTrue
        $r.Reason | Should -Be 'sha-changed'
    }
    It 'applies once 24 hours passed since the last full apply' {
        $r = Test-ApplyNeeded -State (New-State $shaA $now.AddHours(-24)) -RemoteSha $shaA -Now $now -Entry $entry
        $r.Apply | Should -BeTrue
        $r.Reason | Should -Be 'interval-elapsed'
    }
    It 'applies on the first run' {
        (Test-ApplyNeeded -State $null -RemoteSha $shaA -Now $now).Reason | Should -Be 'first-run'
    }
    It 'applies when the host entry changed in hosts.json' {
        $tagged = @{ Role = 'private'; Ring = 'main'; Tags = @('bartender') }
        $r = Test-ApplyNeeded -State (New-State $shaA $now.AddHours(-1)) -RemoteSha $shaA -Now $now -Entry $tagged
        $r.Reason | Should -Be 'host-changed'
    }
    It 'applies when forced' {
        (Test-ApplyNeeded -State (New-State $shaA $now) -RemoteSha $shaA -Now $now -Force).Reason | Should -Be 'forced'
    }
    It 'treats an unreadable timestamp as elapsed' {
        $s = '{"appliedSha":"' + $shaA + '","lastFullApplyAt":"garbage","role":"private","ring":"main","tags":[]}' | ConvertFrom-Json
        (Test-ApplyNeeded -State $s -RemoteSha $shaA -Now $now -Entry $entry).Apply | Should -BeTrue
    }
}

Describe 'State file' {
    It 'round-trips through state.json' {
        $path = Join-Path $TestDrive 'state.json'
        Save-UpdaterState -Path $path -State ([ordered]@{ appliedSha = $shaA; lastFullApplyAt = (Format-IsoTime $now); role = 'remote'; ring = 'release'; tags = @() })
        $s = Read-UpdaterState $path
        $s.appliedSha | Should -Be $shaA
        (Test-ApplyNeeded -State $s -RemoteSha $shaA -Now $now.AddHours(1) -Entry @{ Role = 'remote'; Ring = 'release'; Tags = @() }).Apply | Should -BeFalse
    }
    It 'returns $null for a missing or broken file' {
        Read-UpdaterState (Join-Path $TestDrive 'none.json') | Should -BeNullOrEmpty
        Set-Content (Join-Path $TestDrive 'broken.json') '{ not json'
        Read-UpdaterState (Join-Path $TestDrive 'broken.json') 3>$null | Should -BeNullOrEmpty
    }
}

Describe 'Installed package parsing' {
    It 'reads winget export JSON' {
        $json = '{"Sources":[{"Packages":[{"PackageIdentifier":"Git.Git","Version":"2.52.0"}],"SourceDetails":{"Name":"winget"}}]}'
        $list = ConvertFrom-WingetExport $json
        $list.Count | Should -Be 1
        $list[0].id | Should -Be 'Git.Git'
        $list[0].version | Should -Be '2.52.0'
    }
    It 'reads choco list -r output and ignores other lines' {
        $list = ConvertFrom-ChocoList @('Chocolatey v2.5.1', 'chocolatey|2.5.1', 'gh|2.83.1', '', '2 packages installed.')
        $list.Count | Should -Be 2
        $list[1].id | Should -Be 'gh'
        $list[1].version | Should -Be '2.83.1'
    }
    It 'returns empty arrays for no input' {
        , (ConvertFrom-WingetExport '') | Should -BeOfType [object[]]
        (ConvertFrom-ChocoList @()).Count | Should -Be 0
    }
}

Describe 'New-UpdateReport' {
    BeforeAll {
        $script:sample = (Get-Content "$PSScriptRoot/../../fleet/dashboard/sample/reports.json" -Raw | ConvertFrom-Json).reports[0]
    }
    It 'has the same keys, in the same order, as a dashboard sample report' {
        $r = New-UpdateReport -HostName 'PRV-01' -Entry $entry -AppliedSha $shaA -Now $now -Winget @() -Choco @()
        $parsed = ConvertTo-ReportJson $r | ConvertFrom-Json
        @($parsed.PSObject.Properties.Name) | Should -Be @($sample.PSObject.Properties.Name)
        @($parsed.packages.PSObject.Properties.Name) | Should -Be @('winget', 'choco')
    }
    It 'fills host, tailnet and time' {
        $r = New-UpdateReport -HostName 'LEND-01' -Entry @{ Role = 'lending'; Ring = 'release'; Tags = @('bartender') } -AppliedSha $shaA -Now $now -RebootPending $true
        $r.tailnet | Should -Be 'lending'
        $r.rebootPending | Should -BeTrue
        $r.reportedAt | Should -Match '^2026-11-29T12:00:00[+-]\d{2}:\d{2}$'
    }
    It 'keeps one-element lists as JSON arrays' {
        $r = New-UpdateReport -HostName 'PRV-01' -Entry $entry -AppliedSha $shaA -Now $now `
            -Winget @([ordered]@{ id = 'Git.Git'; version = '2.52.0' }) -Failures @(New-Failure 'choco:vim' 'timeout')
        $json = ConvertTo-ReportJson $r
        $json | Should -Match '"winget":\s*\[\s*\{'
        $json | Should -Match '"failures":\s*\[\s*\{'
        $json | Should -Match '"choco":\s*\[\s*\]'
        ($json | ConvertFrom-Json).failures[0].step | Should -Be 'choco:vim'
    }
    It 'reports an unregistered host with no role and no applied SHA' {
        $r = New-UpdateReport -HostName 'NEW-PC' -Entry $null -AppliedSha '' -Now $now -Failures @(New-Failure 'hosts' 'not registered')
        $r.role | Should -BeNullOrEmpty
        $r.ring | Should -BeNullOrEmpty
        $r.tailnet | Should -BeNullOrEmpty
        $r.appliedSha | Should -BeNullOrEmpty
        $r.failures.Count | Should -Be 1
    }
}

Describe 'Submit-UpdateReport' {
    BeforeEach {
        $script:outbox = Join-Path $TestDrive ([guid]::NewGuid())
        $script:report = New-UpdateReport -HostName 'PRV-01' -Entry $entry -AppliedSha $shaA -Now $now
    }
    It 'keeps the report in the outbox when no endpoint is set' {
        $r = Submit-UpdateReport -Report $report -Endpoint '' -OutboxDir $outbox -Now $now
        $r.Sent | Should -BeFalse
        $r.Reason | Should -Be 'no-endpoint'
        $r.Path | Should -Exist
        (Split-Path -Leaf $r.Path) | Should -Be 'PRV-01-20261129T120000.json'
        (Get-Content $r.Path -Raw | ConvertFrom-Json).appliedSha | Should -Be $shaA
    }
    It 'keeps the report in the outbox when sending fails' {
        $r = Submit-UpdateReport -Report $report -Endpoint 'https://server.example/report' -OutboxDir $outbox -Now $now -Sender { throw 'unreachable' }
        $r.Sent | Should -BeFalse
        $r.Reason | Should -BeLike 'send-failed*unreachable*'
        @(Get-ChildItem $outbox -Filter '*.json').Count | Should -Be 1
    }
    It 'does not write the outbox when sending succeeds' {
        $script:sentTo = $null
        $r = Submit-UpdateReport -Report $report -Endpoint 'https://server.example/report' -OutboxDir $outbox -Now $now -Sender { param($Url, $Json) $script:sentTo = $Url }
        $r.Sent | Should -BeTrue
        $sentTo | Should -Be 'https://server.example/report'
        Test-Path $outbox | Should -BeFalse
    }
    It 'writes UTF-8 without BOM' {
        $r = Submit-UpdateReport -Report $report -Endpoint '' -OutboxDir $outbox -Now $now
        $bytes = [IO.File]::ReadAllBytes($r.Path)
        $bytes[0] | Should -Be ([byte][char]'{')
    }
}

Describe 'Get-ReportUrl' {
    It 'uses reportUrl from config.json when set' {
        $cfg = '{ "reportUrl": "https://manual.example/api/report" }' | ConvertFrom-Json
        Get-ReportUrl -Config $cfg -ServerHost 'WSB3-REMOTE' -DnsSuffix 'tail1.ts.net' | Should -Be 'https://manual.example/api/report'
    }
    It 'builds the tailnet URL from the server host and MagicDNS suffix' {
        $cfg = '{ "reportUrl": "" }' | ConvertFrom-Json
        Get-ReportUrl -Config $cfg -ServerHost 'WSB3-REMOTE' -DnsSuffix 'tail1.ts.net' | Should -Be 'https://wsb3-remote.tail1.ts.net/api/report'
        Get-ReportUrl -Config $null -ServerHost 'WSB3-REMOTE' -DnsSuffix 'tail1.ts.net.' | Should -Be 'https://wsb3-remote.tail1.ts.net/api/report'
    }
    It 'returns $null when the destination cannot be worked out' {
        Get-ReportUrl -Config $null -ServerHost 'WSB3-REMOTE' -DnsSuffix '' | Should -BeNullOrEmpty
        Get-ReportUrl -Config $null -ServerHost '' -DnsSuffix 'tail1.ts.net' | Should -BeNullOrEmpty
    }
}

Describe 'Submit-OutboxReports' {
    BeforeEach {
        $script:outbox = Join-Path $TestDrive ([guid]::NewGuid())
        New-Item -ItemType Directory $outbox | Out-Null
        foreach ($t in '20261129T100000', '20261129T090000', '20261129T110000') {
            Set-Content (Join-Path $outbox "PRV-01-$t.json") $t
        }
        $script:sentOrder = @()
    }
    It 'sends oldest first and deletes what was sent' {
        $r = Submit-OutboxReports -OutboxDir $outbox -Endpoint 'https://s/api/report' -Sender { param($Url, $Json) $script:sentOrder += $Json.Trim() }
        $r.Sent | Should -Be 3
        $r.Remaining | Should -Be 0
        $sentOrder | Should -Be @('20261129T090000', '20261129T100000', '20261129T110000')
        @(Get-ChildItem $outbox).Count | Should -Be 0
    }
    It 'stops at the first failure and keeps the rest' {
        $script:calls = 0
        $r = Submit-OutboxReports -OutboxDir $outbox -Endpoint 'https://s/api/report' -Sender {
            param($Url, $Json)
            $script:calls++
            if ($script:calls -eq 2) { throw 'unreachable' }
        }
        $r.Sent | Should -Be 1
        $r.Remaining | Should -Be 2
        $calls | Should -Be 2
        @(Get-ChildItem $outbox | ForEach-Object Name | Sort-Object) | Should -Be @('PRV-01-20261129T100000.json', 'PRV-01-20261129T110000.json')
    }
    It 'moves a report the server rejects (4xx) to rejected\\ and keeps going' {
        $script:calls = 0
        $r = Submit-OutboxReports -OutboxDir $outbox -Endpoint 'https://s/api/report' -Sender {
            param($Url, $Json)
            $script:calls++
            if ($script:calls -eq 1) {
                $ex = [Exception]::new('bad request')
                $ex | Add-Member -NotePropertyName Response -NotePropertyValue ([pscustomobject]@{ StatusCode = 400 })
                throw $ex
            }
        }
        $r.Sent | Should -Be 2
        $r.Rejected | Should -Be 1
        $r.Remaining | Should -Be 0
        @(Get-ChildItem (Join-Path $outbox 'rejected') | ForEach-Object Name) | Should -Be @('PRV-01-20261129T090000.json')
    }
    It 'stops (and keeps the file) on 4xx answers other than 400/413/415/422' {
        foreach ($code in 403, 404, 408, 429) {
            $script:code = $code
            $r = Submit-OutboxReports -OutboxDir $outbox -Endpoint 'https://s/api/report' -Sender {
                param($Url, $Json)
                $ex = [Exception]::new('http error')
                $ex | Add-Member -NotePropertyName Response -NotePropertyValue ([pscustomobject]@{ StatusCode = $script:code })
                throw $ex
            }
            $r.Sent | Should -Be 0 -Because "$code"
            $r.Rejected | Should -Be 0 -Because "$code"
            $r.Remaining | Should -Be 3 -Because "$code"
        }
        Test-Path (Join-Path $outbox 'rejected') | Should -BeFalse
    }
    It 'treats only 400/413/415/422 as rejected' {
        foreach ($c in 400, 413, 415, 422) { Test-RejectedStatus $c | Should -BeTrue -Because "$c" }
        foreach ($c in 403, 404, 408, 429, 500, 503) { Test-RejectedStatus $c | Should -BeFalse -Because "$c" }
        Test-RejectedStatus $null | Should -BeFalse
    }
    It 'stops on a 5xx answer' {
        $r = Submit-OutboxReports -OutboxDir $outbox -Endpoint 'https://s/api/report' -Sender {
            param($Url, $Json)
            $ex = [Exception]::new('server error')
            $ex | Add-Member -NotePropertyName Response -NotePropertyValue ([pscustomobject]@{ StatusCode = 503 })
            throw $ex
        }
        $r.Sent | Should -Be 0
        $r.Rejected | Should -Be 0
        $r.Remaining | Should -Be 3
    }
    It 'does nothing when the outbox does not exist' {
        $r = Submit-OutboxReports -OutboxDir (Join-Path $TestDrive 'none') -Endpoint 'https://s/api/report' -Sender { throw 'must not be called' }
        $r.Sent | Should -Be 0
        $r.Remaining | Should -Be 0
    }
}

Describe 'Get-SendFailureStatus / Test-FleetHostName' {
    It 'extracts the HTTP status or returns $null' {
        $ex = [Exception]::new('x'); $ex | Add-Member -NotePropertyName Response -NotePropertyValue ([pscustomobject]@{ StatusCode = 413 })
        Get-SendFailureStatus $ex | Should -Be 413
        Get-SendFailureStatus ([Exception]::new('network down')) | Should -BeNullOrEmpty
    }
    It 'validates host names strictly' {
        Test-FleetHostName 'WSB3-REMOTE' | Should -BeTrue
        foreach ($n in '', 'a b', "A`n", 'CON', 'nul', 'COM1', 'LPT9', 'a.b') { Test-FleetHostName $n | Should -BeFalse -Because "'$n'" }
        Test-FleetHostName 'COM10' | Should -BeTrue
    }
}

Describe 'Remove-OldLogs' {
    It 'deletes logs 30 days old or older and keeps the rest' {
        $dir = Join-Path $TestDrive 'logs'
        New-Item -ItemType Directory $dir | Out-Null
        foreach ($n in 'update-20261029.log', 'update-20261030.log', 'update-20261031.log', 'update-20261129.log', 'other-20200101.log', 'update-notes.log') {
            Set-Content (Join-Path $dir $n) 'x'
        }
        $removed = Remove-OldLogs -LogDir $dir -Prefix 'update' -Days 30 -Now $now
        @($removed | ForEach-Object { Split-Path -Leaf $_ }) | Should -Be @('update-20261029.log', 'update-20261030.log')
        @(Get-ChildItem $dir | ForEach-Object Name | Sort-Object) | Should -Be @('other-20200101.log', 'update-20261031.log', 'update-20261129.log', 'update-notes.log')
    }
    It 'names the log after the day' {
        Split-Path -Leaf (Get-LogPath '/x' 'update' $now) | Should -Be 'update-20261129.log'
    }
}

Describe 'Enter-UpdaterLock' {
    It 'refuses a second lock until the first is released' {
        $path = Join-Path $TestDrive 'update.lock'
        $first = Enter-UpdaterLock $path
        $first | Should -Not -BeNullOrEmpty
        try {
            Enter-UpdaterLock $path | Should -BeNullOrEmpty
        } finally {
            Exit-UpdaterLock $first
        }
        $again = Enter-UpdaterLock $path
        $again | Should -Not -BeNullOrEmpty
        Exit-UpdaterLock $again
    }
}

Describe 'ConvertTo-ScriptCommand' {
    It 'quotes values and passes switches and arrays' {
        $cmd = ConvertTo-ScriptCommand -ScriptPath "C:\Program Files\x's\Install-Apps.ps1" -Params ([ordered]@{
            Role = 'lending'; Tags = @('bartender', "o'k"); Update = $true; DryRun = $false })
        $cmd | Should -Be "& 'C:\Program Files\x''s\Install-Apps.ps1' -DryRun:`$false -Role 'lending' -Tags @('bartender','o''k') -Update:`$true"
    }
    It 'passes an empty array as @()' {
        ConvertTo-ScriptCommand -ScriptPath 'a.ps1' -Params @{ Tags = @() } | Should -Be "& 'a.ps1' -Tags @()"
    }
    It 'rejects a parameter name that is not a plain identifier' {
        { ConvertTo-ScriptCommand -ScriptPath 'a.ps1' -Params @{ 'x; rm' = 1 } } | Should -Throw '*invalid parameter name*'
    }
    It 'runs the script in a child process with the parameters' {
        $child = Join-Path $TestDrive 'child.ps1'
        Set-Content $child 'param([string]$Role, [string[]]$Tags, [switch]$DryRun) Write-Host "role=$Role tags=$($Tags -join "+") dry=$DryRun count=$($Tags.Count)"; Get-Item /nonexistent-path; Write-Host "still running"'
        $lines = [System.Collections.ArrayList]::new()
        $code = Invoke-ScriptProcess -ScriptPath $child -Params @{ Role = 'remote'; Tags = @('a', 'b c'); DryRun = $true } -OnLine { param($l) [void]$lines.Add($l) }
        $code | Should -Be 0
        $lines | Should -Contain 'role=remote tags=a+b c dry=True count=2'
        # An error in one statement does not stop the script, just as when run by hand.
        $lines | Should -Contain 'still running'
    }
    It 'returns non-zero when the script is stopped by an uncaught error' {
        $child = Join-Path $TestDrive 'throws.ps1'
        Set-Content $child 'Write-Host before; throw "boom"; Write-Host after'
        $lines = [System.Collections.ArrayList]::new()
        $code = Invoke-ScriptProcess -ScriptPath $child -OnLine { param($l) [void]$lines.Add($l) }
        $code | Should -Not -Be 0
        $lines | Should -Contain 'before'
        $lines | Should -Not -Contain 'after'
    }
}
