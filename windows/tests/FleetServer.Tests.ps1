# Pester 5 tests for FleetServerCore.psm1 (OS-independent; runs on Linux pwsh too).
#   Invoke-Pester -Path windows/tests

BeforeAll {
    Import-Module "$PSScriptRoot/../updater/UpdaterCore.psm1" -Force
    Import-Module "$PSScriptRoot/../fleet-server/FleetServerCore.psm1" -Force
    $script:now = [datetime]'2026-11-29T12:00:00'
    $script:sha = 'a' * 40
    # Round-trip through JSON so the test sees what the server gets from ConvertFrom-Json.
    function New-TestReport([string]$HostName = 'PRV-01', $Sha = $script:sha) {
        $r = New-UpdateReport -HostName $HostName -Entry @{ Role = 'private'; Ring = 'main'; Tags = @() } -AppliedSha $Sha -Now $script:now
        return (ConvertTo-ReportJson $r | ConvertFrom-Json)
    }
}

Describe 'Test-FleetReport' {
    It 'accepts a report built by New-UpdateReport' {
        (Test-FleetReport -Report (New-TestReport)).Valid | Should -BeTrue
    }
    It 'accepts a host that is not in the ledger and a report with nothing applied yet' {
        $r = New-UpdateReport -HostName 'NEW-PC' -Entry $null -AppliedSha '' -Now $now
        (Test-FleetReport -Report (ConvertTo-ReportJson $r | ConvertFrom-Json)).Valid | Should -BeTrue
    }
    It 'rejects a report with a missing key' {
        $r = New-TestReport
        $r.PSObject.Properties.Remove('failures')
        $c = Test-FleetReport -Report $r
        $c.Valid | Should -BeFalse
        $c.Errors | Should -Contain "missing key 'failures'"
    }
    It 'rejects host names that are not safe as file names' {
        foreach ($h in '..\evil', 'a/b', 'a b', ('x' * 64), 'host.json', "PC1`n", 'con', 'NUL', 'Com3', 'lpt9') {
            (Test-FleetReport -Report (New-TestReport $h)).Valid | Should -BeFalse -Because "'$h'"
        }
    }
    It 'rejects an appliedSha that is not a full SHA' {
        (Test-FleetReport -Report (New-TestReport 'PRV-01' 'abc')).Valid | Should -BeFalse
    }
    It 'rejects a reportedAt more than a day in the future, accepts within a day' {
        $r = New-TestReport
        (Test-FleetReport -Report $r -Now ([datetime]'2026-11-27T11:00:00')).Valid | Should -BeFalse
        (Test-FleetReport -Report $r -Now ([datetime]'2026-11-29T12:00:00')).Valid | Should -BeTrue
        (Test-FleetReport -Report $r -Now ([datetime]'2026-11-28T13:00:00')).Valid | Should -BeTrue
    }
    It 'rejects values of the wrong type' {
        $r = New-TestReport; $r.rebootPending = 'yes'
        (Test-FleetReport -Report $r).Valid | Should -BeFalse
        (Test-FleetReport -Report 'text').Valid | Should -BeFalse
        (Test-FleetReport -Report $null).Valid | Should -BeFalse
    }
}

Describe 'New-ReportsDocument' {
    It 'collects the stored reports and skips broken files' {
        $dir = Join-Path $TestDrive 'reports'
        New-Item -ItemType Directory $dir | Out-Null
        Write-Utf8File (Join-Path $dir 'B-PC.json') (ConvertTo-ReportJson (New-UpdateReport -HostName 'B-PC' -Entry $null -Now $now))
        Write-Utf8File (Join-Path $dir 'A-PC.json') (ConvertTo-ReportJson (New-UpdateReport -HostName 'A-PC' -Entry $null -Now $now))
        Write-Utf8File (Join-Path $dir 'broken.json') '{ not json'
        Write-Utf8File (Join-Path $dir 'array.json') '[1,2]'
        Write-Utf8File (Join-Path $dir '.C-PC.tmp') '{}'
        $doc = New-ReportsDocument -ReportsDir $dir -Now $now
        $doc.generatedAt | Should -Be (Format-IsoTime $now)
        @($doc.reports | ForEach-Object host) | Should -Be @('A-PC', 'B-PC')
    }
    It 'returns an empty list when the folder does not exist yet' {
        $doc = New-ReportsDocument -ReportsDir (Join-Path $TestDrive 'none') -Now $now
        @($doc.reports).Count | Should -Be 0
        (ConvertTo-Json $doc) | Should -Match '"reports":\s*\[\s*\]'
    }
}

Describe 'New-DashboardConfig' {
    It 'points the dashboard at GitHub raw and the reports API' {
        $c = New-DashboardConfig
        $c.fleetBase | Should -Be 'https://raw.githubusercontent.com/Hanato238/My_init_setting/{branch}/fleet/'
        $c.branchesApi | Should -Be 'https://api.github.com/repos/Hanato238/My_init_setting/branches/'
        $c.reportsUrl | Should -Be 'api/reports'
        $c.staleHours | Should -Be 24
    }
}

Describe 'Resolve-Route' {
    It 'routes the known paths' {
        Resolve-Route GET '/' | Should -Be 'index'
        Resolve-Route GET '/index.html' | Should -Be 'index'
        Resolve-Route HEAD '/' | Should -Be 'index'
        Resolve-Route GET '/config.json' | Should -Be 'config'
        Resolve-Route GET '/api/reports?x=1' | Should -Be 'reports'
        Resolve-Route POST '/api/report' | Should -Be 'postReport'
    }
    It 'refuses a wrong method and unknown paths' {
        Resolve-Route POST '/' | Should -Be 'methodNotAllowed'
        Resolve-Route GET '/api/report' | Should -Be 'methodNotAllowed'
        Resolve-Route POST '/api/reports' | Should -Be 'methodNotAllowed'
        Resolve-Route GET '/../etc/passwd' | Should -Be 'notFound'
        Resolve-Route GET '/www/index.html' | Should -Be 'notFound'
        Resolve-Route GET '/sample/reports.json' | Should -Be 'notFound'
    }
}

Describe 'Test-FileDiffers' {
    It 'detects a missing or different destination and ignores an identical one' {
        $a = Join-Path $TestDrive 'a.txt'; $b = Join-Path $TestDrive 'b.txt'
        Set-Content $a 'one'
        Test-FileDiffers -Source $a -Destination $b | Should -BeTrue
        Set-Content $b 'one'
        Test-FileDiffers -Source $a -Destination $b | Should -BeFalse
        Set-Content $b 'two'
        Test-FileDiffers -Source $a -Destination $b | Should -BeTrue
    }
}

Describe 'Test-ServerRestartNeeded' {
    It 'leaves a running, unchanged server alone' {
        Test-ServerRestartNeeded -Copied $false -DefinitionChanged $false -TaskState 'Running' | Should -BeFalse
    }
    It 'restarts after a copy, a definition change, or when not running' {
        Test-ServerRestartNeeded -Copied $true -DefinitionChanged $false -TaskState 'Running' | Should -BeTrue
        Test-ServerRestartNeeded -Copied $false -DefinitionChanged $true -TaskState 'Running' | Should -BeTrue
        Test-ServerRestartNeeded -Copied $false -DefinitionChanged $false -TaskState 'Ready' | Should -BeTrue
        Test-ServerRestartNeeded -Copied $false -DefinitionChanged $false -TaskState '' | Should -BeTrue
    }
}

Describe 'Test-LoopbackAddress' {
    It 'accepts loopback addresses only' {
        foreach ($a in '127.0.0.1', '127.5.5.5', '::1', '::ffff:127.0.0.1') { Test-LoopbackAddress $a | Should -BeTrue -Because $a }
        foreach ($a in '100.64.0.5', '192.168.1.2', 'fd7a:115c:a1e0::1', '', 'localhost', $null) { Test-LoopbackAddress $a | Should -BeFalse -Because "'$a'" }
    }
}

Describe 'Test-ReportIsNewer' {
    BeforeAll {
        $script:existing = Join-Path $TestDrive 'PRV-01.json'
        Write-Utf8File $existing '{ "host": "PRV-01", "reportedAt": "2026-11-29T12:00:00+00:00" }'
    }
    It 'accepts a newer or equal report and refuses an older one' {
        Test-ReportIsNewer -Incoming ([pscustomobject]@{ reportedAt = '2026-11-29T13:00:00+00:00' }) -ExistingPath $existing | Should -BeTrue
        Test-ReportIsNewer -Incoming ([pscustomobject]@{ reportedAt = '2026-11-29T12:00:00+00:00' }) -ExistingPath $existing | Should -BeTrue
        Test-ReportIsNewer -Incoming ([pscustomobject]@{ reportedAt = '2026-11-29T11:59:59+00:00' }) -ExistingPath $existing | Should -BeFalse
    }
    It 'accepts when nothing usable is stored' {
        Test-ReportIsNewer -Incoming ([pscustomobject]@{ reportedAt = '2026-01-01T00:00:00+00:00' }) -ExistingPath (Join-Path $TestDrive 'none.json') | Should -BeTrue
        $bad = Join-Path $TestDrive 'bad.json'; Write-Utf8File $bad '{ nope'
        Test-ReportIsNewer -Incoming ([pscustomobject]@{ reportedAt = '2026-01-01T00:00:00+00:00' }) -ExistingPath $bad | Should -BeTrue
    }
}

Describe 'Test-JsonContentType' {
    It 'accepts application/json with or without parameters' {
        foreach ($c in 'application/json', 'application/json; charset=utf-8', 'Application/JSON;charset=UTF-8', ' application/json ') {
            Test-JsonContentType $c | Should -BeTrue -Because "'$c'"
        }
    }
    It 'rejects other or missing content types' {
        foreach ($c in 'text/plain', 'application/x-www-form-urlencoded', 'multipart/form-data; boundary=x', 'application/jsonx', '', $null) {
            Test-JsonContentType $c | Should -BeFalse -Because "'$c'"
        }
    }
}
