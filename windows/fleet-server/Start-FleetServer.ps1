<#
.SYNOPSIS
    管理サーバー本体。各 PC のレポートを受け取って保存し、同期ダッシュボードを配信する
.DESCRIPTION
    http://+:<Port>/ で待ち受ける（tailscale serve が転送する Host ヘッダーを受けるため）。ただし接続元が
    ループバック（この PC の tailscale serve）でないリクエストは 403 で断る。1 リクエストずつ処理する。
      GET  /             ダッシュボード（www\index.html の先頭に <!doctype html> を付けて返す）
      GET  /config.json  ダッシュボードの設定（FleetServerCore.psm1 の New-DashboardConfig）
      GET  /api/reports  保存済みレポートの一覧 { generatedAt, reports: [...] }
      POST /api/report   レポート 1 件を受け取り、検証して server\reports\<host>.json に保存する（上限 1 MB）
    タスクスケジューラ（Register-FleetServer.ps1 が登録する FleetServer）から SYSTEM で起動する。
    送信元の認証はまだしない（tailnet 内からの POST を受け付ける）。LLM（AI）は使わない。
.PARAMETER Port
    待ち受けポート。fleet/server.json の port と同じにする
.PARAMETER DataRoot
    データ置き場。既定 C:\ProgramData\PCManagement
.NOTES
    データ: <DataRoot>\server\reports\<host>.json（Git の外）、ログ: <DataRoot>\logs\fleet-server-YYYYMMDD.log
    Windows PowerShell 5.1 で動くように書いている。
#>

param(
    [int]$Port = 8080,
    [string]$DataRoot = ''
)

$ProgressPreference = 'SilentlyContinue'

Import-Module (Join-Path $PSScriptRoot 'UpdaterCore.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'FleetServerCore.psm1') -Force

if (-not $DataRoot) { $DataRoot = Join-Path $env:ProgramData 'PCManagement' }
$reportsDir = Join-Path $DataRoot 'server\reports'
$logDir     = Join-Path $DataRoot 'logs'
$indexPath  = Join-Path $PSScriptRoot 'www\index.html'
$maxBody    = 1MB

New-Item -ItemType Directory -Force -Path $reportsDir, $logDir | Out-Null

function Write-Log([string]$Message) { Write-UpdaterLog (Get-LogPath $logDir 'fleet-server' (Get-Date)) $Message }

function Send-Response($Context, [int]$Status, [string]$ContentType, [string]$Body) {
    $bytes = [Text.Encoding]::UTF8.GetBytes($Body)
    $res = $Context.Response
    $res.StatusCode = $Status
    $res.ContentType = $ContentType
    $res.Headers['Cache-Control'] = 'no-store'
    $res.ContentLength64 = $bytes.Length
    if ($Context.Request.HttpMethod -ne 'HEAD') { $res.OutputStream.Write($bytes, 0, $bytes.Length) }
    $res.Close()
}

function Send-Json($Context, [int]$Status, $Object) {
    Send-Response $Context $Status 'application/json; charset=utf-8' ($Object | ConvertTo-Json -Depth 8)
}

# Reads the request body, giving up past $maxBody bytes (also when Content-Length is absent / chunked).
function Read-LimitedBody($Request) {
    if ($Request.ContentLength64 -gt $maxBody) { return $null }
    $ms = New-Object IO.MemoryStream
    $buf = New-Object byte[] 8192
    while (($n = $Request.InputStream.Read($buf, 0, $buf.Length)) -gt 0) {
        $ms.Write($buf, 0, $n)
        if ($ms.Length -gt $maxBody) { return $null }
    }
    return [Text.Encoding]::UTF8.GetString($ms.ToArray())
}

function Receive-Report($Context) {
    # Cross-site forms can only send simple content types; requiring JSON blocks them.
    if (-not (Test-JsonContentType ([string]$Context.Request.ContentType))) { Send-Json $Context 415 @{ error = 'content type must be application/json' }; return }
    $body = Read-LimitedBody $Context.Request
    if ($null -eq $body) { Send-Json $Context 413 @{ error = 'body too large' }; return }
    try { $report = $body | ConvertFrom-Json } catch { Send-Json $Context 400 @{ error = 'invalid JSON' }; return }
    $check = Test-FleetReport -Report $report
    if (-not $check.Valid) {
        Write-Log "Rejected report: $($check.Errors -join '; ')"
        Send-Json $Context 400 @{ error = ($check.Errors -join '; ') }
        return
    }
    $path = Join-Path $reportsDir "$($report.host).json"
    # An older report (retried outbox, clock skew) must not replace a newer one.
    if (-not (Test-ReportIsNewer -Incoming $report -ExistingPath $path)) {
        Write-Log "Ignored older report: host=$($report.host) reportedAt=$($report.reportedAt)"
        Send-Json $Context 200 @{ ok = $true; stored = $false }
        return
    }
    # Written through a temp file (not *.json, so the reports list never sees it) and moved into place.
    $tmp  = Join-Path $reportsDir ".$($report.host).tmp"
    Write-Utf8File -Path $tmp -Text $body
    Move-Item -LiteralPath $tmp -Destination $path -Force
    Write-Log "Stored report: host=$($report.host) appliedSha=$($report.appliedSha) failures=$(@($report.failures).Count)"
    Send-Json $Context 200 @{ ok = $true; stored = $true }
}

function Invoke-Request($Context) {
    $req = $Context.Request
    if (-not (Test-LoopbackAddress ([string]$req.RemoteEndPoint.Address))) {
        Write-Log "Refused non-loopback request from $($req.RemoteEndPoint)"
        Send-Json $Context 403 @{ error = 'forbidden' }
        return
    }
    switch (Resolve-Route -Method $req.HttpMethod -Path $req.Url.AbsolutePath) {
        'index' {
            # index.html is written without a doctype (its header comment says the server adds it).
            $html = [IO.File]::ReadAllText($indexPath, [Text.Encoding]::UTF8)
            Send-Response $Context 200 'text/html; charset=utf-8' ("<!doctype html>`n" + $html)
        }
        'config'     { Send-Json $Context 200 (New-DashboardConfig) }
        'reports'    { Send-Json $Context 200 (New-ReportsDocument -ReportsDir $reportsDir -Now (Get-Date)) }
        'postReport' { Receive-Report $Context }
        'methodNotAllowed' { Send-Json $Context 405 @{ error = 'method not allowed' } }
        default            { Send-Json $Context 404 @{ error = 'not found' } }
    }
}

$listener = New-Object System.Net.HttpListener
# http.sys matches the Host header against the prefix; tailscale serve may forward the
# tailnet name, so bind every host name (SYSTEM needs no urlacl). Loopback is checked per request.
$listener.Prefixes.Add("http://+:$Port/")
# One slow client must not stall the single-threaded loop.
try {
    $listener.TimeoutManager.EntityBody = [TimeSpan]::FromSeconds(30)
    $listener.TimeoutManager.IdleConnection = [TimeSpan]::FromSeconds(30)
} catch { }
$listener.Start()
Write-Log "Fleet server listening on port $Port (loopback callers only; reports: $reportsDir)"
try {
    while ($listener.IsListening) {
        try {
            $context = $listener.GetContext()
        } catch {
            # A dropped connection or an aborted request must not end the server; only a stopped listener does.
            Write-Log "GetContext failed: $($_.Exception.Message)"
            if (-not $listener.IsListening) { break }
            Start-Sleep -Milliseconds 100
            continue
        }
        try {
            Invoke-Request $context
        } catch {
            Write-Log "Request failed: $($_.Exception.Message)"
            try { Send-Json $context 500 @{ error = 'internal error' } } catch { }
        }
    }
} finally {
    $listener.Stop()
}
