#Requires -RunAsAdministrator
<#
.SYNOPSIS
    管理サーバー（レポート受信＋ダッシュボード配信）をこの PC に登録する（何度実行しても同じ結果になる）
.DESCRIPTION
    1. C:\ProgramData\PCManagement\bin\ にサーバーのスクリプトと UpdaterCore.psm1、
       bin\www\index.html にダッシュボードをコピーする（タスクが起動するのはこのコピー）
    2. タスク \PCManagement\FleetServer を登録する。SYSTEM、起動時に開始、停止時間の上限なし、失敗したら再起動
    3. tailscale serve は設定しない。tailnet へは workspace の fileserve（proxy.py）が
       https://<この PC>.<tailnet>.ts.net/fleet/ と /api/ を localhost:<Port> に中継する（windows/FLEET.md）
    管理サーバーにする PC は fleet/server.json の host。Invoke-MachineUpdate.ps1 が適用のたびに呼ぶ。
.PARAMETER Port
    待ち受けポート（fleet/server.json の port）
.PARAMETER Unregister
    タスクを削除する（tailscale serve は fileserve のものなので触らない）。C:\ProgramData\PCManagement\server\（保存したレポート）は残す
.PARAMETER DryRun
    何も変更せず、行う内容を表示する
.NOTES
    例: .\Register-FleetServer.ps1
    例: .\Register-FleetServer.ps1 -Unregister
#>

param(
    [int]$Port = 8081,
    [switch]$Unregister,
    [switch]$DryRun
)

Set-ExecutionPolicy Bypass -Scope Process -Force

$taskPath = '\PCManagement\'
$taskName = 'FleetServer'
$dataRoot = Join-Path $env:ProgramData 'PCManagement'
$binDir   = Join-Path $dataRoot 'bin'
$wwwDir   = Join-Path $binDir 'www'
$files    = 'Start-FleetServer.ps1', 'FleetServerCore.psm1', 'Register-FleetServer.ps1'

function Invoke-Step([string]$Label, [scriptblock]$Action) {
    if ($DryRun) {
        Write-Host "[DRY RUN] $Label" -ForegroundColor Yellow
        return
    }
    Write-Host $Label -ForegroundColor Cyan
    & $Action
}

if ($Unregister) {
    if (Get-ScheduledTask -TaskPath $taskPath -TaskName $taskName -ErrorAction SilentlyContinue) {
        Invoke-Step "Unregister task $taskPath$taskName" {
            Stop-ScheduledTask -TaskPath $taskPath -TaskName $taskName -ErrorAction SilentlyContinue
            Unregister-ScheduledTask -TaskPath $taskPath -TaskName $taskName -Confirm:$false
        }
    } else {
        Write-Host "Task $taskPath$taskName is not registered." -ForegroundColor DarkGray
    }
    Write-Host "Reports under $dataRoot\server\ were kept. Remove them manually if no longer needed." -ForegroundColor DarkGray
    return
}

# 1. Copies the task runs. The source is this script's folder (windows\fleet-server\ in a
#    repo snapshot); UpdaterCore.psm1 and the dashboard come from the same snapshot.
#    A file is copied only when its content differs, so an unchanged run leaves the
#    running server alone. When run from bin\ itself there is nothing newer to copy.
Import-Module (Join-Path $PSScriptRoot 'FleetServerCore.psm1') -Force
$copied = $false
$updaterSrc   = Join-Path $PSScriptRoot '..\updater\UpdaterCore.psm1'
$dashboardSrc = Join-Path $PSScriptRoot '..\..\fleet\dashboard\index.html'
if ((Resolve-Path $PSScriptRoot).Path -ne (Resolve-Path $binDir -ErrorAction SilentlyContinue).Path) {
    $pairs = @()
    foreach ($name in $files) { $pairs += , @((Join-Path $PSScriptRoot $name), (Join-Path $binDir $name)) }
    $pairs += , @($updaterSrc, (Join-Path $binDir 'UpdaterCore.psm1'))
    $pairs += , @($dashboardSrc, (Join-Path $wwwDir 'index.html'))
    foreach ($pair in $pairs) {
        if (Test-FileDiffers -Source $pair[0] -Destination $pair[1]) {
            $copied = $true
            Invoke-Step "Copy $(Split-Path -Leaf $pair[0]) -> $(Split-Path -Parent $pair[1])" {
                New-Item -ItemType Directory -Force -Path (Split-Path -Parent $pair[1]) | Out-Null
                Copy-Item -LiteralPath $pair[0] -Destination $pair[1] -Force
            }
        }
    }
    if ($copied) { Invoke-Step "Reset ACLs under $binDir" { icacls $binDir /reset /T /C /Q | Out-Null } }
}

# 2. Task: SYSTEM, at startup, no time limit, restart on failure. Registered again only
#    when missing or its command line (port) differs.
$taskArg = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$(Join-Path $binDir 'Start-FleetServer.ps1')`" -Port $Port"
$existing = Get-ScheduledTask -TaskPath $taskPath -TaskName $taskName -ErrorAction SilentlyContinue
$definitionChanged = (-not $existing) -or (@($existing.Actions)[0].Arguments -ne $taskArg)
if ($definitionChanged) {
    Invoke-Step "Register task $taskPath$taskName (SYSTEM, at startup, restart on failure, port $Port)" {
        $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $taskArg
        $trigger = New-ScheduledTaskTrigger -AtStartup
        $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
        $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
            -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1)
        Register-ScheduledTask -TaskPath $taskPath -TaskName $taskName -Action $action `
            -Trigger $trigger -Principal $principal -Settings $settings -Force `
            -Description 'My_init_setting fleet server (report receiver and dashboard). No AI involved.' | Out-Null
    }
}

$restarted = $false
# (Re)start only when something changed or the server is not running.
$state = if ($existing) { [string]$existing.State } else { '' }
if (Test-ServerRestartNeeded -Copied $copied -DefinitionChanged $definitionChanged -TaskState $state) {
    Invoke-Step "Restart task $taskPath$taskName" {
        Stop-ScheduledTask -TaskPath $taskPath -TaskName $taskName -ErrorAction SilentlyContinue
        # Stop is asynchronous: wait (up to 10 s) so Start does not hit a task that is still Running.
        $deadline = (Get-Date).AddSeconds(10)
        while ((Get-Date) -lt $deadline -and [string](Get-ScheduledTask -TaskPath $taskPath -TaskName $taskName -ErrorAction SilentlyContinue).State -eq 'Running') {
            Start-Sleep -Milliseconds 500
        }
        Start-ScheduledTask -TaskPath $taskPath -TaskName $taskName
    }
    $restarted = $true
} else {
    Write-Host "Task $taskPath$taskName is running and unchanged; left as is." -ForegroundColor DarkGray
}

# 3. tailscale serve はここでは設定しない。tailnet への公開は workspace の fileserve（proxy.py、127.0.0.1:8080）が受け持ち、
#    https://<この PC>/fleet/ と /api/ をこのサーバー（localhost:<Port>）に中継する。

# 4. After a (re)start, wait a little for the server to answer (a warning only).
if ($restarted) {
    Invoke-Step "Wait for http://localhost:$Port/config.json (up to 10 s)" {
        $up = $false
        for ($i = 0; $i -lt 10 -and -not $up; $i++) {
            try { Invoke-WebRequest -Uri "http://localhost:$Port/config.json" -UseBasicParsing -TimeoutSec 2 | Out-Null; $up = $true }
            catch { Start-Sleep -Seconds 1 }
        }
        if (-not $up) { Write-Warning "The server did not answer on port $Port within 10 s. Check $dataRoot\logs\fleet-server-*.log" }
    }
}

Write-Host "Registered. Log: $dataRoot\logs\fleet-server-YYYYMMDD.log" -ForegroundColor Green
