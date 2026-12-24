# Shared logic for the auto-update scripts (Invoke-MachineUpdate.ps1 / Invoke-UserUpdate.ps1).
#
# Everything here is plain PowerShell with no Windows-only calls (no registry, no
# scheduled tasks, no winget/choco), so it can be unit-tested with Pester on any OS
# (see tests/UpdaterCore.Tests.ps1). Windows-specific work stays in the scripts.
# No LLM / AI service is involved anywhere: decisions are simple SHA and time checks.
#
# Compatible with Windows PowerShell 5.1: watch out for one-element arrays being
# unrolled by the pipeline / function return (use `,$list` or @() at the call site).

# --- Repository ---
# The only place that names the GitHub repository. Public repo, unauthenticated API
# (60 requests/hour/IP); each run uses at most one API call.
$script:RepoOwner = 'Hanato238'
$script:RepoName  = 'My_init_setting'

function Get-FleetUrl {
    param(
        [Parameter(Mandatory)][ValidateSet('Hosts', 'Server', 'Branch', 'Zip')][string]$Kind,
        [string]$Ref = 'main'
    )
    switch ($Kind) {
        # hosts.json always comes from main, whatever ring the host follows.
        'Hosts'  { return "https://raw.githubusercontent.com/$script:RepoOwner/$script:RepoName/main/fleet/hosts.json" }
        # server.json (which host runs the dashboard / report server) also always comes from main.
        'Server' { return "https://raw.githubusercontent.com/$script:RepoOwner/$script:RepoName/main/fleet/server.json" }
        'Branch' { return "https://api.github.com/repos/$script:RepoOwner/$script:RepoName/branches/$Ref" }
        'Zip'    { return "https://github.com/$script:RepoOwner/$script:RepoName/archive/$Ref.zip" }
    }
}

# Folder name GitHub uses inside archive/<sha>.zip.
function Get-ZipRootName([string]$Sha) { return "$script:RepoName-$Sha" }

function Test-CommitSha([string]$Sha) { return [bool]($Sha -match '^[0-9a-f]{40}$') }

# --- Host ledger (fleet/hosts.json) ---
# Returns @{ Role; Ring; Tags } for the host, or $null when it is not registered.
# Throws when the entry exists but is malformed, so a typo never gets applied.
# Property lookup on PSCustomObject is case-insensitive, matching $env:COMPUTERNAME.
function Get-HostEntry {
    param([Parameter(Mandatory)]$Hosts, [Parameter(Mandatory)][string]$HostName)
    $prop = $Hosts.PSObject.Properties[$HostName]
    if ($null -eq $prop) { return $null }
    $e = $prop.Value
    if ($e.role -notin 'private', 'remote', 'lending') { throw "hosts.json: invalid role '$($e.role)' for $HostName" }
    if ([string]$e.ring -notmatch '^[A-Za-z0-9._/-]+$') { throw "hosts.json: invalid ring '$($e.ring)' for $HostName" }
    $tags = @()
    if ($null -ne $e.tags) { $tags = @($e.tags | Where-Object { $_ } | ForEach-Object { [string]$_ }) }
    return @{ Role = [string]$e.role; Ring = [string]$e.ring; Tags = $tags }
}

# lending PCs live in their own Tailnet; everything else is in the owner's.
function Get-TailnetName([string]$Role) {
    if (-not $Role) { return $null }
    if ($Role -eq 'lending') { return 'lending' }
    return 'own'
}

# private uses interactive browser login; remote / lending join unattended with an auth key from bws / env.
function Get-TailscaleLoginMode([string]$Role) {
    if (-not $Role) { throw 'Role is required.' }
    if ($Role -eq 'private') { return 'interactive' }
    if ($Role -in 'remote', 'lending') { return 'unattended-authkey' }
    throw "Unknown role '$Role'"
}

function Get-TailscaleAuthKeyEnvName([string]$Role) {
    if ((Get-TailscaleLoginMode $Role) -eq 'interactive') { return $null }
    return "TAILSCALE_AUTHKEY_$($Role.ToUpperInvariant())"
}

function Get-TailscaleUpArgs {
    param(
        [Parameter(Mandatory)][string]$Role,
        [string]$AuthKeyFile = ''
    )
    if ((Get-TailscaleLoginMode $Role) -eq 'interactive') {
        return , @('up')
    }
    if ([string]::IsNullOrWhiteSpace($AuthKeyFile)) {
        throw "AuthKeyFile is required for role '$Role'."
    }
    return , @('up', '--unattended', "--auth-key=file:$AuthKeyFile")
}

# --- Apply decision ---
# Apply when forced, when the ring moved to a new commit, when the host's role / ring /
# tags changed in hosts.json (hosts.json lives on main, so a release host's ring SHA
# does not move), or when the last full apply is older than $IntervalHours (daily
# drift correction). Otherwise report only.
# $State is the object read from state.json (or $null on the first run).
function Test-ApplyNeeded {
    param(
        $State,
        [Parameter(Mandatory)][string]$RemoteSha,
        [Parameter(Mandatory)][datetime]$Now,
        $Entry = $null,
        [int]$IntervalHours = 24,
        [switch]$Force
    )
    if ($Force) { return @{ Apply = $true; Reason = 'forced' } }
    if ($null -eq $State -or -not $State.appliedSha) { return @{ Apply = $true; Reason = 'first-run' } }
    if ($State.appliedSha -ne $RemoteSha) { return @{ Apply = $true; Reason = 'sha-changed' } }
    if ($Entry -and (Get-EntryKey $Entry.Role $Entry.Ring $Entry.Tags) -ne (Get-EntryKey $State.role $State.ring $State.tags)) {
        return @{ Apply = $true; Reason = 'host-changed' }
    }

    $last = ConvertTo-DateTimeOrNull $State.lastFullApplyAt
    if ($null -eq $last) { return @{ Apply = $true; Reason = 'interval-elapsed' } }
    if (($Now - $last).TotalHours -ge $IntervalHours) { return @{ Apply = $true; Reason = 'interval-elapsed' } }
    return @{ Apply = $false; Reason = 'up-to-date' }
}

function Get-EntryKey($Role, $Ring, $Tags) {
    return '{0}|{1}|{2}' -f $Role, $Ring, ((@($Tags) | Where-Object { $_ } | Sort-Object) -join ',')
}

function ConvertTo-DateTimeOrNull($Value) {
    if ($null -eq $Value -or "$Value" -eq '') { return $null }
    # ConvertFrom-Json in pwsh 7 already turns ISO strings into [datetime].
    if ($Value -is [datetime]) { return $Value }
    $parsed = [datetimeoffset]::MinValue
    if ([datetimeoffset]::TryParse([string]$Value, [Globalization.CultureInfo]::InvariantCulture,
            [Globalization.DateTimeStyles]::None, [ref]$parsed)) {
        return $parsed.LocalDateTime
    }
    return $null
}

# ISO 8601 with offset, the format the dashboard reads (e.g. 2026-11-29T08:41:00+09:00).
function Format-IsoTime([datetime]$Time) { return $Time.ToString('yyyy-MM-ddTHH:mm:sszzz', [Globalization.CultureInfo]::InvariantCulture) }

# --- State file (state.json) ---
function Read-UpdaterState([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    try {
        return Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json
    } catch {
        Write-Warning "Could not parse state ${Path}: $_"
        return $null
    }
}

function Save-UpdaterState {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][System.Collections.IDictionary]$State)
    Write-Utf8File -Path $Path -Text ($State | ConvertTo-Json -Depth 5)
}

# UTF-8 without BOM (Set-Content -Encoding UTF8 adds a BOM on 5.1).
function Write-Utf8File([string]$Path, [string]$Text) {
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    [System.IO.File]::WriteAllText($Path, $Text, (New-Object System.Text.UTF8Encoding $false))
}

# --- Installed package lists (for the report) ---
# `winget export --include-versions` JSON -> @(@{ id; version }).
# -IncludeSource adds source (winget / msstore) for the setup window; the report keeps id / version only.
function ConvertFrom-WingetExport([string]$Json, [switch]$IncludeSource) {
    $list = @()
    if (-not $Json) { return , $list }
    $data = $Json | ConvertFrom-Json
    foreach ($src in @($data.Sources)) {
        $srcName = ''
        if ($src -and $src.SourceDetails -and $src.SourceDetails.Name) { $srcName = [string]$src.SourceDetails.Name }
        foreach ($pkg in @($src.Packages)) {
            if ($pkg -and $pkg.PackageIdentifier) {
                $item = [ordered]@{ id = [string]$pkg.PackageIdentifier; version = [string]$pkg.Version }
                if ($IncludeSource) { $item.source = $srcName }
                $list += $item
            }
        }
    }
    return , $list
}

# `choco list -r` lines ("id|version") -> @(@{ id; version }).
function ConvertFrom-ChocoList([string[]]$Lines) {
    $list = @()
    foreach ($line in @($Lines)) {
        if ($line -match '^([^|\s]+)\|(.+)$') {
            $list += [ordered]@{ id = $Matches[1]; version = $Matches[2].Trim() }
        }
    }
    return , $list
}

# `npm ls -g --depth=0 --json` JSON -> @(@{ id; version }).
function ConvertFrom-NpmList([string]$Json) {
    $list = @()
    if (-not $Json) { return , $list }
    try { $data = $Json | ConvertFrom-Json } catch { return , $list }
    if ($null -eq $data -or $null -eq $data.dependencies) { return , $list }
    foreach ($p in $data.dependencies.PSObject.Properties) {
        $ver = if ($p.Value -and $p.Value.version) { [string]$p.Value.version } else { '' }
        $list += [ordered]@{ id = [string]$p.Name; version = $ver }
    }
    return , $list
}

# `uv tool list` lines ("name v1.2.3") -> @(@{ id; version }).
function ConvertFrom-UvToolList([string[]]$Lines) {
    $list = @()
    foreach ($line in @($Lines)) {
        if ($line -match '^([^\s-]\S*)\s+v(\S+)') {
            $list += [ordered]@{ id = $Matches[1]; version = $Matches[2].Trim() }
        }
    }
    return , $list
}

# `cargo install --list` lines ("name v1.2.3:") -> @(@{ id; version }).
function ConvertFrom-CargoInstallList([string[]]$Lines) {
    $list = @()
    foreach ($line in @($Lines)) {
        if ($line -match '^([^\s]\S*)\s+v([^\s:]+):') {
            $list += [ordered]@{ id = $Matches[1]; version = $Matches[2].Trim() }
        }
    }
    return , $list
}

# Merges fleet/packages/{base,<Role>,tags/<tag>}.json using the same union order as Install-Apps.ps1.
function Get-ExpectedPackages {
    param(
        [Parameter(Mandatory)][string]$PackagesDir,
        [Parameter(Mandatory)][string]$Role,
        [string[]]$Tags = @()
    )
    $keys  = 'winget', 'wingetUser', 'choco', 'local', 'npm', 'uv', 'cargo'
    $files = @((Join-Path $PackagesDir 'base.json'), (Join-Path $PackagesDir "$Role.json"))
    foreach ($tag in @($Tags | Where-Object { $_ })) { $files += Join-Path $PackagesDir "tags\$tag.json" }

    $merged = [ordered]@{}
    foreach ($k in $keys) { $merged[$k] = @() }
    foreach ($file in $files) {
        if (-not (Test-Path -LiteralPath $file)) { throw "Package list not found: $file" }
        $json = Get-Content -LiteralPath $file -Raw -Encoding UTF8 | ConvertFrom-Json
        foreach ($k in $keys) {
            if ($null -eq $json.$k) { continue }
            foreach ($id in @($json.$k | Where-Object { $_ })) {
                if ($id -notin $merged[$k]) { $merged[$k] += [string]$id }
            }
        }
    }
    return $merged
}

# Matches expected packages against installed inventories (winget, choco, npm, uv, cargo).
function Get-AppInstallStatus {
    param(
        [Parameter(Mandatory)]$Expected,
        [Parameter(Mandatory)]$Installed,
        $ToolAvailable = @{}
    )
    $bucketOf = @{
        winget     = 'winget'
        wingetUser = 'winget'
        choco      = 'choco'
        local      = 'choco'
        npm        = 'npm'
        uv         = 'uv'
        cargo      = 'cargo'
    }
    $lookup = @{}
    foreach ($bucket in 'winget', 'choco', 'npm', 'uv', 'cargo') {
        $map = @{}
        foreach ($pkg in @($Installed[$bucket])) {
            if ($pkg -and $pkg.id) { $map[([string]$pkg.id).ToLowerInvariant()] = [string]$pkg.version }
        }
        $lookup[$bucket] = $map
    }

    $items = New-Object System.Collections.ArrayList
    $installedCount = 0
    foreach ($mgr in 'winget', 'wingetUser', 'choco', 'local', 'npm', 'uv', 'cargo') {
        $bucket = $bucketOf[$mgr]
        $map = $lookup[$bucket]
        $hasTool = -not ($ToolAvailable -and $ToolAvailable.Contains($bucket) -and -not $ToolAvailable[$bucket])
        foreach ($id in @($Expected[$mgr] | Where-Object { $_ })) {
            $key = ([string]$id).ToLowerInvariant()
            $isInstalled = $map.ContainsKey($key)
            $ver = if ($isInstalled) { $map[$key] } else { '' }
            $note = if (-not $isInstalled -and -not $hasTool) { "$bucket 未導入" } else { '' }
            if ($isInstalled) { $installedCount++ }
            [void]$items.Add([ordered]@{
                Manager   = $mgr
                Id        = [string]$id
                Installed = $isInstalled
                Version   = $ver
                Note      = $note
            })
        }
    }
    $total = $items.Count
    return @{
        Items     = @($items)
        Installed = $installedCount
        Total     = $total
        Missing   = $total - $installedCount
    }
}

# --- Report ---
# One entry of reports[] in fleet/dashboard/sample/reports.json. Key order and names
# must stay in sync with fleet/dashboard/index.html.
function New-UpdateReport {
    param(
        [Parameter(Mandatory)][string]$HostName,
        $Entry,                 # Get-HostEntry result, or $null for an unregistered host
        [string]$AppliedSha,
        [Parameter(Mandatory)][datetime]$Now,
        [bool]$RebootPending = $false,
        $Winget = @(),
        $Choco  = @(),
        $Failures = @()
    )
    $role = $null; $ring = $null
    if ($Entry) { $role = $Entry.Role; $ring = $Entry.Ring }
    $sha = $null
    if ($AppliedSha) { $sha = $AppliedSha }
    return [ordered]@{
        host          = $HostName
        role          = $role
        tailnet       = Get-TailnetName $role
        ring          = $ring
        appliedSha    = $sha
        reportedAt    = Format-IsoTime $Now
        rebootPending = $RebootPending
        packages      = [ordered]@{ winget = @($Winget); choco = @($Choco) }
        failures      = @($Failures)
    }
}

function New-Failure([string]$Step, [string]$Message) { return [ordered]@{ step = $Step; message = $Message } }

function ConvertTo-ReportJson($Report) { return ($Report | ConvertTo-Json -Depth 6) }

# --- Sending / outbox ---
# Phase 2 has no server yet: with no endpoint, or when sending fails, the report is
# kept in the outbox for phase 3 to deliver. $Sender is injected so tests can fake it.
function Save-ReportToOutbox {
    param([Parameter(Mandatory)]$Report, [Parameter(Mandatory)][string]$OutboxDir, [Parameter(Mandatory)][datetime]$Now)
    $name = '{0}-{1}.json' -f $Report.host, $Now.ToString('yyyyMMddTHHmmss', [Globalization.CultureInfo]::InvariantCulture)
    $path = Join-Path $OutboxDir $name
    Write-Utf8File -Path $path -Text (ConvertTo-ReportJson $Report)
    return $path
}

function Submit-UpdateReport {
    param(
        [Parameter(Mandatory)]$Report,
        [string]$Endpoint,
        [Parameter(Mandatory)][string]$OutboxDir,
        [Parameter(Mandatory)][datetime]$Now,
        [scriptblock]$Sender = { param($Url, $Json) Invoke-RestMethod -Uri $Url -Method Post -Body ([Text.Encoding]::UTF8.GetBytes($Json)) -ContentType 'application/json; charset=utf-8' -UseBasicParsing -TimeoutSec 15 | Out-Null }
    )
    if (-not $Endpoint) {
        return @{ Sent = $false; Reason = 'no-endpoint'; Path = (Save-ReportToOutbox -Report $Report -OutboxDir $OutboxDir -Now $Now) }
    }
    try {
        & $Sender $Endpoint (ConvertTo-ReportJson $Report)
        return @{ Sent = $true; Reason = 'sent'; Path = $null }
    } catch {
        return @{ Sent = $false; Reason = "send-failed: $($_.Exception.Message)"; Path = (Save-ReportToOutbox -Report $Report -OutboxDir $OutboxDir -Now $Now) }
    }
}

# Where to send reports: config.json's reportUrl when set (manual override), otherwise
# the report server on the tailnet over tailscale serve HTTPS. $null when it cannot be
# worked out (no server host / no MagicDNS suffix); the caller then keeps the outbox.
function Get-ReportUrl {
    param($Config, [string]$ServerHost, [string]$DnsSuffix)
    if ($Config -and $Config.reportUrl) { return [string]$Config.reportUrl }
    if (-not $ServerHost -or -not $DnsSuffix) { return $null }
    return 'https://{0}.{1}/api/report' -f $ServerHost.ToLowerInvariant(), $DnsSuffix.Trim().Trim('.')
}

# Host names become file names and DNS labels: letters, digits and hyphens only, 1-63
# characters, and not a Windows reserved device name (CON, NUL, COM1 ...). \A...\z because
# `$` would also match before a trailing newline.
function Test-FleetHostName([string]$Name) {
    if ($Name -notmatch '\A[A-Za-z0-9-]{1,63}\z') { return $false }
    if ($Name -match '\A(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])\z') { return $false }
    return $true
}

# HTTP status carried by a send failure (Invoke-RestMethod: Exception.Response.StatusCode),
# or $null for network errors / anything without a response.
function Get-SendFailureStatus($ErrorRecord) {
    $ex = if ($ErrorRecord -is [System.Management.Automation.ErrorRecord]) { $ErrorRecord.Exception } else { $ErrorRecord }
    if ($null -eq $ex -or $null -eq $ex.PSObject.Properties['Response'] -or $null -eq $ex.Response) { return $null }
    try { return [int]$ex.Response.StatusCode } catch { return $null }
}

# Only these answers mean "this file will never be accepted" (bad request, too large,
# unprocessable). Anything else (404, 403, 408, 429, 5xx, no response) is retried next run.
function Test-RejectedStatus($Status) {
    return ($null -ne $Status -and @(400, 413, 415, 422) -contains [int]$Status)
}

# Resends outbox reports oldest first (the file name ends with a sortable timestamp).
# A sent file is deleted. A 400/413/415/422 answer means the server will never accept that file, so
# it is moved to outbox\rejected\ and the run goes on; a network error or any other status stops the
# run so order is kept and an unreachable server is not tried once per file.
# Returns @{ Sent; Rejected; Remaining; Warnings }.
function Submit-OutboxReports {
    param(
        [Parameter(Mandatory)][string]$OutboxDir,
        [Parameter(Mandatory)][string]$Endpoint,
        [scriptblock]$Sender = { param($Url, $Json) Invoke-RestMethod -Uri $Url -Method Post -Body ([Text.Encoding]::UTF8.GetBytes($Json)) -ContentType 'application/json; charset=utf-8' -UseBasicParsing -TimeoutSec 15 | Out-Null }
    )
    $sent = 0; $rejected = 0; $warnings = @()
    if (-not (Test-Path -LiteralPath $OutboxDir)) { return @{ Sent = 0; Rejected = 0; Remaining = 0; Warnings = @() } }
    $files = @(Get-ChildItem -LiteralPath $OutboxDir -Filter '*.json' -File | Sort-Object { $_.Name -replace '^.*-(\d{8}T\d{6})\.json$', '$1' }, Name)
    $stopped = $false
    foreach ($f in $files) {
        $ok = $false
        try {
            & $Sender $Endpoint (Get-Content -LiteralPath $f.FullName -Raw -Encoding UTF8)
            $ok = $true
        } catch {
            $status = Get-SendFailureStatus $_
            if (-not (Test-RejectedStatus $status)) { $stopped = $true; break }
            try {
                $rejectedDir = Join-Path $OutboxDir 'rejected'
                New-Item -ItemType Directory -Force -Path $rejectedDir | Out-Null
                Move-Item -LiteralPath $f.FullName -Destination (Join-Path $rejectedDir $f.Name) -Force
                $rejected++
            } catch {
                $warnings += "could not move $($f.Name) to rejected: $($_.Exception.Message)"
                $stopped = $true; break
            }
        }
        if ($ok) {
            # Already delivered: a failed delete only means a harmless resend next time.
            try { Remove-Item -LiteralPath $f.FullName -Force } catch { $warnings += "sent but could not delete $($f.Name): $($_.Exception.Message)" }
            $sent++
        }
    }
    return @{ Sent = $sent; Rejected = $rejected; Remaining = $files.Count - $sent - $rejected; Warnings = @($warnings) }
}

# --- Logs ---
function Get-LogPath([string]$LogDir, [string]$Prefix, [datetime]$Now) {
    return Join-Path $LogDir ('{0}-{1}.log' -f $Prefix, $Now.ToString('yyyyMMdd', [Globalization.CultureInfo]::InvariantCulture))
}

# Deletes <Prefix>-YYYYMMDD.log files whose date (from the name) is $Days or more
# before $Now. Returns the removed paths.
function Remove-OldLogs {
    param([Parameter(Mandatory)][string]$LogDir, [string]$Prefix = 'update', [int]$Days = 30, [Parameter(Mandatory)][datetime]$Now)
    $removed = @()
    if (-not (Test-Path -LiteralPath $LogDir)) { return , $removed }
    $cutoff = $Now.Date.AddDays(-$Days)
    foreach ($f in Get-ChildItem -LiteralPath $LogDir -Filter "$Prefix-*.log" -File) {
        if ($f.Name -notmatch "^$([regex]::Escape($Prefix))-(\d{8})\.log$") { continue }
        $date = [datetime]::ParseExact($Matches[1], 'yyyyMMdd', [Globalization.CultureInfo]::InvariantCulture)
        if ($date -le $cutoff) {
            Remove-Item -LiteralPath $f.FullName -Force
            $removed += $f.FullName
        }
    }
    return , $removed
}

# Writes "yyyy-MM-dd HH:mm:ss message" to the log file (when given) and the console.
function Write-UpdaterLog([string]$Path, [string]$Message) {
    $line = '{0} {1}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture), $Message
    Write-Host $line
    if ($Path) { Add-Content -LiteralPath $Path -Value $line -Encoding UTF8 }
}

# --- Running the setup scripts ---
# Each setup script runs in its own PowerShell process (the same executable as the
# caller: powershell.exe under the task, pwsh on Linux for -DryRun checks), so it
# behaves exactly as when run by hand: an error that ends one statement does not
# abort the whole script, as it would inside the caller's try/catch.
# Builds the -Command text for -EncodedCommand. Values are single-quoted literals.
function ConvertTo-ScriptCommand {
    param([Parameter(Mandatory)][string]$ScriptPath, [System.Collections.IDictionary]$Params = @{})
    $quote = { param($v) "'" + ([string]$v -replace "'", "''") + "'" }
    $parts = @('&', (& $quote $ScriptPath))
    foreach ($key in @($Params.Keys | Sort-Object)) {
        if ($key -notmatch '^[A-Za-z][A-Za-z0-9]*$') { throw "invalid parameter name '$key'" }
        $v = $Params[$key]
        if ($v -is [bool] -or $v -is [switch]) {
            $parts += '-{0}:${1}' -f $key, ([bool]$v).ToString().ToLowerInvariant()
        } elseif ($v -is [array]) {
            $items = @($v | ForEach-Object { & $quote $_ })
            $parts += '-{0} @({1})' -f $key, ($items -join ',')
        } else {
            $parts += '-{0} {1}' -f $key, (& $quote $v)
        }
    }
    return ($parts -join ' ')
}

# Runs the script in a child process, passing each output line to $OnLine. Returns 0
# when the script ran to the end, non-zero when an uncaught error stopped it. The
# script's own exit code is not used: it would mostly be the last winget / choco
# exit code, which is non-zero for harmless cases such as "no upgrade available".
function Invoke-ScriptProcess {
    param([Parameter(Mandatory)][string]$ScriptPath, [System.Collections.IDictionary]$Params = @{}, [scriptblock]$OnLine = { param($l) Write-Host $l })
    $exe = (Get-Process -Id $PID).Path
    # *>&1 turns Write-Host / warnings / errors into plain stdout lines, so nothing goes
    # straight to the console past the pipe (the host would otherwise decide).
    $command = "`$ProgressPreference = 'SilentlyContinue'; " + (ConvertTo-ScriptCommand -ScriptPath $ScriptPath -Params $Params) +
        ' *>&1 | ForEach-Object { "$_" }; exit 0'
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
    & $exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand $encoded 2>&1 | ForEach-Object { & $OnLine "$_" }
    return $LASTEXITCODE
}

# --- Lock ---
# Holding the file open with FileShare.None is the lock: a second run fails to open
# it, and the OS releases it if the process dies, so there is no stale-lock cleanup.
# Returns the open stream (dispose it to unlock) or $null when already locked.
function Enter-UpdaterLock([string]$Path) {
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    try {
        return [System.IO.File]::Open($Path, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
    } catch [System.IO.IOException] {
        return $null
    }
}

function Exit-UpdaterLock($Lock) { if ($Lock) { $Lock.Dispose() } }

# --- Setup window (Show-SetupWindow.ps1) ---
# Builds the status lines the setup window shows from what the window has read, so the
# wording and the "may a run start now" decision can be tested without Windows.
#   $Hosts       parsed fleet/hosts.json of the local copy ($null when it could not be read)
#   $HostsError  why it could not be read
#   $State       state.json of the machine stage ($null before the first apply)
#   $Task        @{ State; LastRunTime; LastTaskResult } of the MachineUpdate task ($null when not registered)
#   $Locked      update.lock is held, i.e. a machine stage is running (task or by hand)
#   $LocalHead   commit of the local copy (git rev-parse HEAD), '' when unknown
# Returns @{ Lines = @(@{ Text; Level = ok|info|warn|error }); Registered; Busy }.
function Get-SetupStatus {
    param(
        [Parameter(Mandatory)][string]$HostName,
        $Hosts = $null,
        [string]$HostsError = '',
        $State = $null,
        $Task = $null,
        [bool]$Locked = $false,
        [string]$LocalHead = ''
    )
    $lines = New-Object System.Collections.ArrayList
    $add = { param($Text, $Level) [void]$lines.Add(@{ Text = $Text; Level = $Level }) }
    $short = { param($Sha) if ($Sha -and $Sha.Length -ge 7) { $Sha.Substring(0, 7) } else { [string]$Sha } }

    # Ledger
    $registered = $false
    if ($null -eq $Hosts) {
        & $add "ホスト: $HostName — fleet/hosts.json を読めません（$HostsError）" 'error'
    } else {
        $entry = $null
        try { $entry = Get-HostEntry -Hosts $Hosts -HostName $HostName } catch { & $add "ホスト: $HostName — $($_.Exception.Message)" 'error' }
        if ($entry) {
            $registered = $true
            $tags = if (@($entry.Tags).Count) { @($entry.Tags) -join ', ' } else { 'なし' }
            & $add "ホスト: $HostName　ロール: $($entry.Role)　ring: $($entry.Ring)　tags: $tags" 'ok'
        } elseif ($lines.Count -eq 0) {
            & $add "ホスト: $HostName — fleet/hosts.json に未登録です。登録して main に push し、「最新にする」を押してください" 'error'
        }
    }

    # Applied commit
    if ($null -eq $State -or -not $State.appliedSha) {
        & $add '適用済み: まだありません（初回セットアップ前）' 'warn'
    } else {
        $at = ConvertTo-DateTimeOrNull $State.lastFullApplyAt
        $when = if ($at) { $at.ToString('yyyy-MM-dd HH:mm') } else { '日時不明' }
        & $add "適用済み: $(& $short ([string]$State.appliedSha))（$when）" 'ok'
    }
    if ($LocalHead) { & $add "手元のコピー: $(& $short $LocalHead)" 'info' }

    # Scheduled task
    $running = $false
    if ($null -eq $Task) {
        & $add '自動更新のタスク: 未登録（「2. セットアップ／今すぐ更新」で登録されます）' 'warn'
    } else {
        $running = [string]$Task.State -in 'Running', 'Queued'
        $last = if ($Task.LastRunTime -is [datetime] -and $Task.LastRunTime.Year -gt 2000) { $Task.LastRunTime.ToString('yyyy-MM-dd HH:mm') } else { '' }
        $code = [int64]$Task.LastTaskResult
        if ($running) {
            & $add '自動更新のタスク: 実行中' 'info'
        } elseif (-not $last -or $code -eq 0x41303) {
            # 0x41303 = SCHED_S_TASK_HAS_NOT_RUN
            & $add '自動更新のタスク: 登録済み（まだ一度も動いていません）' 'info'
        } elseif ($code -eq 0) {
            & $add "自動更新のタスク: 登録済み　前回 $last 成功" 'ok'
        } else {
            & $add ("自動更新のタスク: 登録済み　前回 $last 失敗（終了コード 0x{0:X}）。ログを確認してください" -f $code) 'error'
        }
    }

    $busy = $running -or $Locked
    if ($busy) { & $add 'マシン段が実行中です。終わるまで実行系のボタンは使えません（初回は1時間ほどかかります）' 'warn' }

    return @{ Lines = @($lines); Registered = $registered; Busy = $busy }
}

# --- Replacing what is already there (Remove-OldSetup.ps1 and the setup window) ---
# "既存を消して入れ直す" has three parts; every decision is made here so it can be tested:
#   1. Get-OldSetupPlan         an earlier / different copy of this setup (tasks, bin\, repo\, old Start-Setup files)
#   2. Get-PackageConflicts     ledger apps that are on the PC by another way than the ledger says
#   3. Get-UnmanagedPackages    apps not in the ledger, offered for removal only when the user ticks them
# Matching is by exact package ID only (never by display name), so a look-alike is never removed.

# Inventory a manager's packages show up in: wingetUser / msstore are listed by winget, local by choco.
function Get-PackageBucket([string]$Manager) {
    if ($Manager -in 'winget', 'wingetUser', 'msstore') { return 'winget' }
    if ($Manager -in 'choco', 'local') { return 'choco' }
    return $Manager
}

function Get-PackageKey([string]$Manager, [string]$Id) {
    return '{0}|{1}' -f (Get-PackageBucket $Manager), $Id.ToLowerInvariant()
}

# @{ winget; choco; npm; uv; cargo } inventories -> @{ bucket = @{ lowercase id = package } }.
function Get-InventoryLookup($Installed) {
    $lookup = @{}
    foreach ($bucket in 'winget', 'choco', 'npm', 'uv', 'cargo') {
        $map = @{}
        foreach ($pkg in @($Installed[$bucket])) {
            if ($pkg -and $pkg.id) { $map[([string]$pkg.id).ToLowerInvariant()] = $pkg }
        }
        $lookup[$bucket] = $map
    }
    return $lookup
}

# fleet/packages/equivalents.json (parsed) -> @(group, ...), a group being @(@{ Manager; Id }, ...):
# packages that are the same app under different managers / IDs. Keys starting with _ are comments.
# Throws on an unknown manager, a group of fewer than two, or a package in two groups, so a typo
# never decides what gets uninstalled.
function ConvertFrom-PackageEquivalents($Data) {
    $allowed = 'winget', 'msstore', 'choco', 'npm', 'uv', 'cargo'
    $groups = @()
    $seen = @{}
    if ($null -eq $Data) { return , $groups }
    foreach ($g in @($Data.groups)) {
        if ($null -eq $g) { continue }
        $members = @()
        foreach ($p in $g.PSObject.Properties) {
            if ($p.Name -like '_*') { continue }
            if ($p.Name -notin $allowed) { throw "equivalents.json: unknown manager '$($p.Name)'" }
            foreach ($id in @($p.Value | Where-Object { $_ })) {
                $key = '{0}|{1}' -f $p.Name, ([string]$id).ToLowerInvariant()
                if ($seen.ContainsKey($key)) { throw "equivalents.json: '$($p.Name) $id' is in more than one group" }
                $seen[$key] = $true
                $members += @{ Manager = [string]$p.Name; Id = [string]$id }
            }
        }
        if ($members.Count -lt 2) { throw "equivalents.json: a group needs two or more packages ($(@($members | ForEach-Object { $_.Id }) -join ', '))" }
        $groups += , $members
    }
    return , $groups
}

$script:LedgerManagers = 'winget', 'wingetUser', 'choco', 'local', 'npm', 'uv', 'cargo'

# Part 2. Ledger apps found under another manager or ID listed with them in equivalents.json.
#   $Expected     Get-ExpectedPackages result
#   $Installed    @{ winget; choco; npm; uv; cargo } inventories (@(@{ id; version }))
#   $Equivalents  ConvertFrom-PackageEquivalents result
# choco / npm / uv / cargo keep their own record of what they installed, so a hit there always
# counts. winget also lists apps that choco or a plain installer put there (it matches the Apps &
# features entry), so a hit only in winget may be the ledger's own install: it counts only while
# the ledger's way does not see the app. The same holds for two IDs of one manager (a choco
# package and its .install dependency). Those cases go to Skipped and are left alone.
# A package that is itself in the ledger is never a conflict.
# Returns @{ Conflicts = @(@{ Manager; Id; Version; LedgerManager; LedgerId }); Skipped = @(... + Reason) }.
function Get-PackageConflicts {
    param([Parameter(Mandatory)]$Expected, [Parameter(Mandatory)]$Installed, $Equivalents = @())
    $inv = Get-InventoryLookup $Installed
    $ledger = @{}
    foreach ($mgr in $script:LedgerManagers) {
        foreach ($id in @($Expected[$mgr] | Where-Object { $_ })) { $ledger[(Get-PackageKey $mgr $id)] = $true }
    }
    $groupOf = @{}
    foreach ($g in @($Equivalents)) {
        foreach ($m in @($g)) { $groupOf[(Get-PackageKey $m.Manager $m.Id)] = $g }
    }

    $conflicts = New-Object System.Collections.ArrayList
    $skipped   = New-Object System.Collections.ArrayList
    $taken = @{}
    foreach ($mgr in $script:LedgerManagers) {
        foreach ($id in @($Expected[$mgr] | Where-Object { $_ })) {
            $lkey = Get-PackageKey $mgr $id
            if (-not $groupOf.ContainsKey($lkey)) { continue }
            $lbucket = Get-PackageBucket $mgr
            $ledgerSeen = $inv[$lbucket].ContainsKey(([string]$id).ToLowerInvariant())
            foreach ($m in @($groupOf[$lkey])) {
                $mkey = Get-PackageKey $m.Manager $m.Id
                if ($mkey -eq $lkey -or $ledger.ContainsKey($mkey) -or $taken.ContainsKey($mkey)) { continue }
                $mbucket = Get-PackageBucket $m.Manager
                $pkg = $inv[$mbucket][$m.Id.ToLowerInvariant()]
                if (-not $pkg) { continue }
                $item = [ordered]@{
                    Manager       = $m.Manager
                    Id            = [string]$pkg.id
                    Version       = [string]$pkg.version
                    LedgerManager = $mgr
                    LedgerId      = [string]$id
                }
                if ($ledgerSeen -and ($mbucket -eq 'winget' -or $mbucket -eq $lbucket)) {
                    $item.Reason = '台帳の方法でも入っていると見えるため、同じものの可能性があり触りません'
                    [void]$skipped.Add($item)
                    continue
                }
                $taken[$mkey] = $true
                [void]$conflicts.Add($item)
            }
        }
    }
    return @{ Conflicts = @($conflicts); Skipped = @($skipped) }
}

# Not offered in part 3: runtimes and Windows parts many apps depend on, the package managers
# themselves, and what this setup installs outside the ledger (Office, WSL / Ubuntu).
function Get-DefaultProtectedPackages {
    return @{
        winget = @('Microsoft.VCRedist.*', 'Microsoft.VCLibs*', 'Microsoft.UI.Xaml*', 'Microsoft.DotNet.*',
                   'Microsoft.WindowsAppRuntime*', 'Microsoft.Edge', 'Microsoft.EdgeWebView2Runtime', 'Microsoft.AppInstaller',
                   'Microsoft.DesktopAppInstaller', 'Microsoft.OneDrive', 'Microsoft.WindowsTerminal', 'Microsoft.Office',
                   'Microsoft.WSL', 'Canonical.Ubuntu*', 'Microsoft.VisualStudio.*')
        choco  = @('chocolatey', 'chocolatey-*', 'KB*', 'vcredist*', 'dotnet*', 'netfx*')
        npm    = @('npm', 'corepack')
        uv     = @()
        cargo  = @()
    }
}

# Part 3. Packages winget / choco / npm -g / uv tool / cargo list that the ledger does not name.
# Left out: ledger apps and everything in their equivalents group (that is part 2), the choco
# .install / .portable package behind a ledger choco package, winget entries from the msstore
# source (built-in and OEM Store apps), and $Protected (wildcards per inventory, default above).
# Returns @(@{ Manager; Id; Version }) sorted by manager and ID; nothing is ticked by default.
function Get-UnmanagedPackages {
    param([Parameter(Mandatory)]$Expected, [Parameter(Mandatory)]$Installed, $Equivalents = @(), $Protected = $null)
    if ($null -eq $Protected) { $Protected = Get-DefaultProtectedPackages }
    $known = @{}
    foreach ($mgr in $script:LedgerManagers) {
        foreach ($id in @($Expected[$mgr] | Where-Object { $_ })) {
            $known[(Get-PackageKey $mgr $id)] = $true
            if ((Get-PackageBucket $mgr) -eq 'choco') {
                $known[(Get-PackageKey 'choco' "$id.install")] = $true
                $known[(Get-PackageKey 'choco' "$id.portable")] = $true
            }
        }
    }
    foreach ($g in @($Equivalents)) {
        $inLedger = @(@($g) | Where-Object { $known.ContainsKey((Get-PackageKey $_.Manager $_.Id)) }).Count -gt 0
        if ($inLedger) { foreach ($m in @($g)) { $known[(Get-PackageKey $m.Manager $m.Id)] = $true } }
    }

    $list = New-Object System.Collections.ArrayList
    foreach ($bucket in 'winget', 'choco', 'npm', 'uv', 'cargo') {
        foreach ($pkg in @($Installed[$bucket])) {
            if (-not $pkg -or -not $pkg.id) { continue }
            $id = [string]$pkg.id
            if ($known.ContainsKey((Get-PackageKey $bucket $id))) { continue }
            if ($bucket -eq 'winget' -and [string]$pkg.source -eq 'msstore') { continue }
            $isProtected = $false
            foreach ($pattern in @($Protected[$bucket])) { if ($pattern -and $id -like $pattern) { $isProtected = $true; break } }
            if ($isProtected) { continue }
            [void]$list.Add([ordered]@{ Manager = $bucket; Id = $id; Version = [string]$pkg.version })
        }
    }
    return , @($list | Sort-Object { $_.Manager }, { $_.Id })
}

# True when $Path is $Parent or inside it (case-insensitive, as on Windows).
function Test-PathWithin([string]$Path, [string]$Parent) {
    if (-not $Path -or -not $Parent) { return $false }
    $p = $Path.TrimEnd('\', '/')
    $q = $Parent.TrimEnd('\', '/')
    if ($p -ieq $q) { return $true }
    return $p.StartsWith($q + '\', [StringComparison]::OrdinalIgnoreCase) -or $p.StartsWith($q + '/', [StringComparison]::OrdinalIgnoreCase)
}

# Part 1. What a reinstall removes of an earlier or different copy of this setup. The inputs are
# what Remove-OldSetup.ps1 found on the PC:
#   $Tasks        names of the scheduled tasks under \PCManagement\
#   $IsServerHost this PC is the host of fleet/server.json (its FleetServer task and server files stay)
#   $DataRoot     C:\ProgramData\PCManagement
#   $BinItems     names directly under bin\
#   $RepoItems    folder names under repo\
#   $AppliedSha   appliedSha of state.json (that snapshot stays: the user stage and the server run from it)
#   $DataItems    names directly under $DataRoot
#   $LegacyPaths  full paths of old Start-Setup.ps1 leftovers that exist
#   $RepoRoot     the copy this setup runs from: never removed, nor anything that contains it
# Kept on purpose: logs\, outbox\ (unsent reports), server\ (received reports), config.json, state.json
# (role for the lending check; the forced run rewrites it), update.lock, force-next-run.
# Returns @(@{ Kind = task|path; Target; Reason }).
function Get-OldSetupPlan {
    param(
        [string[]]$Tasks = @(),
        [bool]$IsServerHost = $false,
        [Parameter(Mandatory)][string]$DataRoot,
        [string[]]$BinItems = @(),
        [string[]]$RepoItems = @(),
        [string]$AppliedSha = '',
        [string[]]$DataItems = @(),
        [string[]]$LegacyPaths = @(),
        [string]$RepoRoot = ''
    )
    $plan = New-Object System.Collections.ArrayList
    # Plain string joins: Join-Path would need the C: drive to exist (tests run on Linux too).
    $sep = if ($DataRoot.Contains('\')) { '\' } else { '/' }
    $join = { param($a, $b) $a.TrimEnd('\', '/') + $sep + $b }
    $addPath = {
        param($Path, $Reason)
        if ($RepoRoot -and (Test-PathWithin $RepoRoot $Path)) { return }
        [void]$plan.Add([ordered]@{ Kind = 'path'; Target = $Path; Reason = $Reason })
    }

    foreach ($t in @($Tasks | Where-Object { $_ })) {
        if ($t -in 'MachineUpdate', 'UserUpdate') {
            [void]$plan.Add([ordered]@{ Kind = 'task'; Target = $t; Reason = '消したあと Register-Updater.ps1 がこのフォルダの版で登録し直す' })
        } elseif ($t -eq 'FleetServer') {
            if (-not $IsServerHost) { [void]$plan.Add([ordered]@{ Kind = 'task'; Target = $t; Reason = 'この PC は fleet/server.json の host ではない' }) }
        } else {
            [void]$plan.Add([ordered]@{ Kind = 'task'; Target = $t; Reason = '今の版にないタスク' })
        }
    }

    $binKeep = @('Invoke-MachineUpdate.ps1', 'Invoke-UserUpdate.ps1', 'Register-Updater.ps1', 'UpdaterCore.psm1')
    if ($IsServerHost) { $binKeep += 'Start-FleetServer.ps1', 'FleetServerCore.psm1', 'Register-FleetServer.ps1', 'www' }
    foreach ($name in @($BinItems | Where-Object { $_ })) {
        if ($name -notin $binKeep) { & $addPath (& $join (& $join $DataRoot 'bin') $name) 'bin\ にある今の版にないファイル' }
    }

    foreach ($name in @($RepoItems | Where-Object { $_ })) {
        if ($AppliedSha -and $name -ieq $AppliedSha) { continue }
        & $addPath (& $join (& $join $DataRoot 'repo') $name) '適用中でない古いスナップショット'
    }

    foreach ($name in @($DataItems | Where-Object { $_ })) {
        if ($name -in 'tmp', 'winget-export.json') { & $addPath (& $join $DataRoot $name) '途中で止まった実行の残り' }
    }

    foreach ($path in @($LegacyPaths | Where-Object { $_ })) {
        & $addPath $path '旧来の Start-Setup.ps1 の残り'
    }
    return , @($plan)
}

# 'manager|id' (how the window passes a ticked package to Remove-OldSetup.ps1) -> @{ Manager; Id }.
function ConvertFrom-PackageRef([string]$Ref) {
    if ($Ref -notmatch '^([A-Za-z]+)\|(.+)$') { throw "invalid package '$Ref' (expected manager|id)" }
    $r = @{ Manager = $Matches[1]; Id = $Matches[2] }
    [void](Get-UninstallCommand $r.Manager $r.Id)   # validates both
    return $r
}

# The uninstall command line for one package: @{ Exe; Arguments }. The ID is checked so it can
# only ever be one argument. Exe is a command name; the caller resolves winget for SYSTEM / PATH.
function Get-UninstallCommand([string]$Manager, [string]$Id) {
    if ($Id -notmatch '\A[A-Za-z0-9@][A-Za-z0-9@._/+-]*\z') { throw "invalid package id '$Id'" }
    switch ($Manager) {
        { $_ -in 'winget', 'wingetUser' } { return @{ Exe = 'winget'; Arguments = @('uninstall', '-e', '--id', $Id, '--silent', '--accept-source-agreements') } }
        'msstore' { return @{ Exe = 'winget'; Arguments = @('uninstall', '-e', '--id', $Id, '--source', 'msstore', '--silent', '--accept-source-agreements') } }
        { $_ -in 'choco', 'local' } { return @{ Exe = 'choco'; Arguments = @('uninstall', $Id, '-y') } }
        'npm'   { return @{ Exe = 'npm'; Arguments = @('uninstall', '-g', $Id) } }
        'uv'    { return @{ Exe = 'uv'; Arguments = @('tool', 'uninstall', $Id) } }
        'cargo' { return @{ Exe = 'cargo'; Arguments = @('uninstall', $Id) } }
    }
    throw "unknown manager '$Manager'"
}

Export-ModuleMember -Function Get-FleetUrl, Get-ZipRootName, Test-CommitSha, Get-HostEntry, Get-TailnetName,
    Get-TailscaleLoginMode, Get-TailscaleAuthKeyEnvName, Get-TailscaleUpArgs,
    Test-ApplyNeeded, ConvertTo-DateTimeOrNull, Format-IsoTime, Read-UpdaterState, Save-UpdaterState, Write-Utf8File,
    ConvertFrom-WingetExport, ConvertFrom-ChocoList, ConvertFrom-NpmList, ConvertFrom-UvToolList, ConvertFrom-CargoInstallList,
    Get-ExpectedPackages, Get-AppInstallStatus, New-UpdateReport, New-Failure, ConvertTo-ReportJson,
    Save-ReportToOutbox, Submit-UpdateReport, Get-ReportUrl, Test-FleetHostName, Get-SendFailureStatus, Test-RejectedStatus, Submit-OutboxReports, ConvertTo-ScriptCommand, Invoke-ScriptProcess, Get-LogPath, Remove-OldLogs, Write-UpdaterLog, Enter-UpdaterLock, Exit-UpdaterLock, Get-SetupStatus,
    Get-PackageBucket, ConvertFrom-PackageEquivalents, Get-PackageConflicts, Get-DefaultProtectedPackages, Get-UnmanagedPackages,
    Test-PathWithin, Get-OldSetupPlan, ConvertFrom-PackageRef, Get-UninstallCommand
