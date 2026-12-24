#Requires -RunAsAdministrator
<#
.SYNOPSIS
    管理サーバー（レポート受信＋ダッシュボード配信）をこの PC に登録する（何度実行しても同じ結果になる）
.DESCRIPTION
    1. C:\ProgramData\PCManagement\bin\ にサーバーのスクリプトと UpdaterCore.psm1、
       bin\www\index.html にダッシュボードをコピーする（タスクが起動するのはこのコピー）
    2. タスク \PCManagement\FleetServer を登録する。SYSTEM、起動時に開始、停止時間の上限なし、失敗したら再起動
    3. tailscale serve で https://<この PC>.<tailnet>.ts.net/ を localhost:<Port> に向ける
       （tailnet 側で HTTPS 証明書を有効にしておく。手順は windows/FLEET.md）
    管理サーバーにする PC は fleet/server.json の host。Invoke-MachineUpdate.ps1 が適用のたびに呼ぶ。
.PARAMETER Port
    待ち受けポート（fleet/server.json の port）
.PARAMETER Unregister
    タスクを削除し、tailscale serve を解除する。C:\ProgramData\PCManagement\server\（保存したレポート）は残す
.PARAMETER DryRun
    何も変更せず、行う内容を表示する
.NOTES
    例: .\Register-FleetServer.ps1
    例: .\Register-FleetServer.ps1 -Unregister
#>

param(
    [int]$Port = 8080,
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

# SYSTEM's PATH may not have tailscale; same lookup as the setup scripts.
function Get-TailscaleExe {
    $cmd = Get-Command tailscale -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    return Join-Path $env:ProgramFiles 'Tailscale\tailscale.exe'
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
    $ts = Get-TailscaleExe
    if (Test-Path -LiteralPath $ts) {
        Invoke-Step 'tailscale serve --https=443 off' { & $ts serve --https=443 off | Out-Null }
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

# Runs tailscale.exe with a time limit: `serve` can sit waiting for someone to enable
# Serve / HTTPS in the admin console. Returns the output; throws on failure or timeout.
function Invoke-TailscaleServe([string]$Exe, [string[]]$Arguments, [int]$TimeoutSeconds = 30) {
    $out = Join-Path ([IO.Path]::GetTempPath()) "tailscale-serve-$PID.txt"
    $err = "$out.err"
    $p = Start-Process -FilePath $Exe -ArgumentList $Arguments -NoNewWindow -PassThru -RedirectStandardOutput $out -RedirectStandardError $err
    $finished = $p.WaitForExit($TimeoutSeconds * 1000)
    if (-not $finished) { try { $p.Kill() } catch { } }
    $text = ((@($out, $err) | Where-Object { Test-Path -LiteralPath $_ } | ForEach-Object { Get-Content -LiteralPath $_ -Raw }) -join "`n").Trim()
    Remove-Item -LiteralPath $out, $err -Force -ErrorAction SilentlyContinue
    if ($text) { Write-Host $text -ForegroundColor DarkGray }
    if (-not $finished) { throw "tailscale serve did not finish in ${TimeoutSeconds}s (enable Serve / HTTPS in the admin console? see windows/FLEET.md): $text" }
    if ($p.ExitCode -ne 0) { throw "tailscale serve exited with $($p.ExitCode) (is HTTPS enabled for the tailnet? see windows/FLEET.md): $text" }
}

# 3. Publish over the tailnet with HTTPS (the tailnet must have HTTPS certificates enabled).
$ts = Get-TailscaleExe
if (Test-Path -LiteralPath $ts) {
    Invoke-Step "tailscale serve --bg --https=443 http://localhost:$Port" {
        Invoke-TailscaleServe $ts @('serve', '--bg', '--https=443', "http://localhost:$Port")
    }
} elseif ($DryRun) {
    Write-Host '[DRY RUN] tailscale.exe not found: tailscale serve would fail.' -ForegroundColor Yellow
} else {
    throw "tailscale.exe not found ($ts). Install Tailscale first."
}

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
