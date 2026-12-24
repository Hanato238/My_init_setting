# Pure logic of the fleet report server (Start-FleetServer.ps1).
#
# No HttpListener / file-system layout / Windows-only calls here, so it can be unit-tested
# with Pester on any OS (see tests/FleetServer.Tests.ps1). The listener loop and the
# scheduled task stay in the scripts.
# No LLM / AI service is involved: validation and routing are plain rules.
#
# Compatible with Windows PowerShell 5.1.

# Test-CommitSha and Get-FleetUrl live in UpdaterCore.psm1. It sits next to this file in
# bin\ (and www\ on the server) and in ..\updater\ in the repository.
$script:corePath = @(
    (Join-Path $PSScriptRoot 'UpdaterCore.psm1'),
    (Join-Path (Join-Path (Split-Path -Parent $PSScriptRoot) 'updater') 'UpdaterCore.psm1')
) | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
if (-not $script:corePath) { throw 'UpdaterCore.psm1 not found next to FleetServerCore.psm1 or in ..\updater.' }
Import-Module $script:corePath -DisableNameChecking

# Keys every report must have (see New-UpdateReport in UpdaterCore.psm1).
$script:RequiredReportKeys = 'host', 'role', 'tailnet', 'ring', 'appliedSha', 'reportedAt', 'rebootPending', 'packages', 'failures'

# --- Validation ---
# Returns @{ Valid; Errors }. $Hosts (fleet/hosts.json) is accepted for the caller's
# convenience but not required to match: a host missing from the ledger is still stored,
# and the dashboard shows it as "not in the ledger".
function Test-FleetReport {
    param($Report, $Hosts, [datetime]$Now = (Get-Date))
    $errors = @()
    if ($null -eq $Report -or $Report -isnot [pscustomobject]) {
        return @{ Valid = $false; Errors = @('report must be a JSON object') }
    }
    foreach ($key in $script:RequiredReportKeys) {
        if ($null -eq $Report.PSObject.Properties[$key]) { $errors += "missing key '$key'" }
    }
    if ($errors.Count -gt 0) { return @{ Valid = $false; Errors = $errors } }

    # The host name becomes a file name, so keep it to a strict set of characters.
    if (-not (Test-FleetHostName ([string]$Report.host))) { $errors += 'invalid host name' }
    # null / empty = nothing applied yet (New-UpdateReport); anything else must be a full SHA.
    if ($Report.appliedSha -and -not (Test-CommitSha ([string]$Report.appliedSha))) { $errors += 'invalid appliedSha' }
    if ($Report.rebootPending -isnot [bool]) { $errors += 'rebootPending must be a boolean' }
    if ($null -eq $Report.packages -or $Report.packages -isnot [pscustomobject]) { $errors += 'packages must be an object' }
    $parsed = [datetime]::MinValue
    if (-not [datetime]::TryParse([string]$Report.reportedAt, [ref]$parsed)) { $errors += 'invalid reportedAt' }
    elseif ($parsed -gt $Now.AddDays(1)) { $errors += 'reportedAt is in the future' }
    return @{ Valid = ($errors.Count -eq 0); Errors = $errors }
}

# True for application/json, with or without parameters (`; charset=utf-8`).
function Test-JsonContentType([string]$ContentType) {
    return ($ContentType -match '\A\s*application/json\s*(;.*)?\z')
}

# --- Documents the dashboard reads ---
# { generatedAt; reports: [...] } from every <host>.json in $ReportsDir, sorted by host.
# Files that are not valid JSON objects are skipped (a half-written or hand-edited file
# must not break the whole board).
function New-ReportsDocument {
    param([Parameter(Mandatory)][string]$ReportsDir, [Parameter(Mandatory)][datetime]$Now)
    $reports = @()
    if (Test-Path -LiteralPath $ReportsDir) {
        foreach ($f in (Get-ChildItem -LiteralPath $ReportsDir -Filter '*.json' -File | Sort-Object Name)) {
            try {
                $r = Get-Content -LiteralPath $f.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
                if ($r -is [pscustomobject] -and $null -ne $r.PSObject.Properties['host']) { $reports += $r }
            } catch { }
        }
    }
    return [ordered]@{ generatedAt = (Format-IsoTime $Now); reports = @($reports) }
}

# What the dashboard's config.json returns. The repository URLs come from Get-FleetUrl so
# the repository is named in one place only.
function New-DashboardConfig {
    $hostsUrl = Get-FleetUrl Hosts
    return [ordered]@{
        fleetBase   = ($hostsUrl -replace '/main/fleet/hosts\.json$', '/{branch}/fleet/')
        branchesApi = (Get-FleetUrl Branch -Ref '')
        reportsUrl  = 'api/reports'
        staleHours  = 24
    }
}

# --- Routing ---
# Only index.html is ever served as a file; nothing in the path is used to open files.
function Resolve-Route {
    param([Parameter(Mandatory)][string]$Method, [Parameter(Mandatory)][string]$Path)
    $p = ($Path -split '[?#]')[0]
    $m = $Method.ToUpperInvariant()
    $routes = @{
        '/'            = @{ Name = 'index';      Methods = 'GET', 'HEAD' }
        '/index.html'  = @{ Name = 'index';      Methods = 'GET', 'HEAD' }
        '/config.json' = @{ Name = 'config';     Methods = 'GET', 'HEAD' }
        '/api/reports' = @{ Name = 'reports';    Methods = 'GET', 'HEAD' }
        '/api/report'  = @{ Name = 'postReport'; Methods = , 'POST' }
    }
    if (-not $routes.ContainsKey($p)) { return 'notFound' }
    if ($m -notin $routes[$p].Methods) { return 'methodNotAllowed' }
    return $routes[$p].Name
}

# --- Request checks (Start-FleetServer.ps1) ---
# The listener binds every interface so tailscale serve's Host header is accepted; only
# loopback callers (tailscale serve on this PC) may use it. IPv4 127.0.0.0/8, ::1 and
# the IPv4-mapped ::ffff:127.x.x.x.
function Test-LoopbackAddress([string]$Address) {
    if (-not $Address) { return $false }
    $a = ($Address -replace '%.*$', '') -replace '^::ffff:', ''
    $ip = $null
    if (-not [System.Net.IPAddress]::TryParse($a, [ref]$ip)) { return $false }
    return [System.Net.IPAddress]::IsLoopback($ip)
}

# True when the incoming report should replace the stored one: nothing stored (or the
# stored file is unreadable), or the incoming reportedAt is not older than the stored one.
function Test-ReportIsNewer {
    param([Parameter(Mandatory)]$Incoming, [Parameter(Mandatory)][string]$ExistingPath)
    if (-not (Test-Path -LiteralPath $ExistingPath)) { return $true }
    try {
        $old = ConvertTo-DateTimeOrNull ((Get-Content -LiteralPath $ExistingPath -Raw -Encoding UTF8 | ConvertFrom-Json).reportedAt)
    } catch { return $true }
    $new = ConvertTo-DateTimeOrNull $Incoming.reportedAt
    if ($null -eq $old -or $null -eq $new) { return $true }
    return $new -ge $old
}

# --- Register-FleetServer helpers ---
# True when the destination is missing or its SHA256 differs from the source.
function Test-FileDiffers {
    param([Parameter(Mandatory)][string]$Source, [Parameter(Mandatory)][string]$Destination)
    if (-not (Test-Path -LiteralPath $Destination)) { return $true }
    return (Get-FileHash -LiteralPath $Source -Algorithm SHA256).Hash -ne (Get-FileHash -LiteralPath $Destination -Algorithm SHA256).Hash
}

# The server task is (re)started only when it has to be: a file was copied, the task
# definition changed, or it is not running. Otherwise it keeps serving (the machine
# update posts its own report to this server right after).
function Test-ServerRestartNeeded {
    param([bool]$Copied, [bool]$DefinitionChanged, [string]$TaskState)
    return ($Copied -or $DefinitionChanged -or $TaskState -ne 'Running')
}

Export-ModuleMember -Function Test-LoopbackAddress, Test-ReportIsNewer, Test-FileDiffers, Test-ServerRestartNeeded, Test-FleetReport, Test-JsonContentType, New-ReportsDocument, New-DashboardConfig, Resolve-Route
