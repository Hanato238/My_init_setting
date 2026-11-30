#Requires -RunAsAdministrator
<#
.SYNOPSIS
    自動更新スクリプトをタスクスケジューラに登録する（何度実行しても同じ結果になる）
.DESCRIPTION
    \PCManagement\ フォルダに2つのタスクを作る。
      MachineUpdate : SYSTEM で Invoke-MachineUpdate.ps1。起動の5分後と、6時間ごと
      UserUpdate    : 全ユーザーのログオン時に、その人の権限で Invoke-UserUpdate.ps1
    タスクが起動するのは C:\ProgramData\PCManagement\bin\ のコピー。登録時にこのフォルダから写し、
    以後はマシン段が適用のたびに新しいコミットの版で置き換える。
.PARAMETER Unregister
    2つのタスクを削除する。C:\ProgramData\PCManagement\（状態・ログ・outbox）は残す
.PARAMETER RunNow
    登録後すぐに、マシン段のタスクを SHA に関係なく1回動かして終わるまで待ち、続けてユーザー段をこの人の権限で流す。
    新しい PC の初回セットアップはこれ1本で行う（Start-Setup.ps1 -Update も中でこれを呼ぶ）
.PARAMETER DryRun
    何も変更せず、行う内容を表示する
.NOTES
    例: .\Register-Updater.ps1
    例: .\Register-Updater.ps1 -RunNow
    例: .\Register-Updater.ps1 -Unregister
#>

param(
    [switch]$Unregister,
    [switch]$RunNow,
    [switch]$DryRun
)

Set-ExecutionPolicy Bypass -Scope Process -Force

$taskPath    = '\PCManagement\'
$machineTask = 'MachineUpdate'
$userTask    = 'UserUpdate'
$dataRoot    = Join-Path $env:ProgramData 'PCManagement'
$binDir      = Join-Path $dataRoot 'bin'
$files       = 'Invoke-MachineUpdate.ps1', 'Invoke-UserUpdate.ps1', 'Register-Updater.ps1', 'UpdaterCore.psm1'

function Invoke-Step([string]$Label, [scriptblock]$Action) {
    if ($DryRun) {
        Write-Host "[DRY RUN] $Label" -ForegroundColor Yellow
        return
    }
    Write-Host $Label -ForegroundColor Cyan
    & $Action
}

function Remove-UpdaterTask([string]$Name) {
    if (Get-ScheduledTask -TaskPath $taskPath -TaskName $Name -ErrorAction SilentlyContinue) {
        Invoke-Step "Unregister task $taskPath$Name" { Unregister-ScheduledTask -TaskPath $taskPath -TaskName $Name -Confirm:$false }
    } else {
        Write-Host "Task $taskPath$Name is not registered." -ForegroundColor DarkGray
    }
}

if ($Unregister) {
    Remove-UpdaterTask $machineTask
    Remove-UpdaterTask $userTask
    Write-Host "Data under $dataRoot was kept. Remove it manually if no longer needed." -ForegroundColor DarkGray
    return
}

# 1. Data folder and the copies the tasks run.
#    SYSTEM / Administrators full control, Users read only. /reset on the children drops
#    any ACEs from before the folder was locked down (inherited "Users: create files").
Invoke-Step "Prepare $binDir (SYSTEM/Administrators only, Users read)" {
    New-Item -ItemType Directory -Force -Path $binDir | Out-Null
    icacls $dataRoot /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' '*S-1-5-32-545:(OI)(CI)RX' | Out-Null
    icacls "$dataRoot\*" /reset /T /C /Q | Out-Null
}
foreach ($name in $files) {
    $src = Join-Path $PSScriptRoot $name
    Invoke-Step "Copy $name -> $binDir" { Copy-Item -LiteralPath $src -Destination (Join-Path $binDir $name) -Force }
}

function New-PsAction([string]$Script) {
    $arg = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$(Join-Path $binDir $Script)`""
    return New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $arg
}

# 2. Machine stage: SYSTEM, 5 minutes after boot and every 6 hours.
Invoke-Step "Register task $taskPath$machineTask (SYSTEM, at startup +5 min and every 6 hours)" {
    $boot = New-ScheduledTaskTrigger -AtStartup
    $boot.Delay = 'PT5M'
    # No RepetitionDuration = repeat indefinitely.
    $every6h = New-ScheduledTaskTrigger -Once -At (Get-Date).Date.AddHours(1) -RepetitionInterval (New-TimeSpan -Hours 6)
    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Hours 3)
    Register-ScheduledTask -TaskPath $taskPath -TaskName $machineTask -Action (New-PsAction 'Invoke-MachineUpdate.ps1') `
        -Trigger $boot, $every6h -Principal $principal -Settings $settings -Force `
        -Description 'My_init_setting auto-update script (machine stage). No AI involved.' | Out-Null
}

# 3. User stage: every user's logon, with their own rights (elevated for admins without
#    a prompt; standard users run it limited). The group name is localized, so it is
#    resolved from the well-known SID of BUILTIN\Users.
Invoke-Step "Register task $taskPath$userTask (any user, at logon)" {
    $usersGroup = (New-Object System.Security.Principal.SecurityIdentifier 'S-1-5-32-545').Translate([System.Security.Principal.NTAccount]).Value
    $logon = New-ScheduledTaskTrigger -AtLogOn
    $logon.Delay = 'PT1M'
    $principal = New-ScheduledTaskPrincipal -GroupId $usersGroup -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Hours 2)
    Register-ScheduledTask -TaskPath $taskPath -TaskName $userTask -Action (New-PsAction 'Invoke-UserUpdate.ps1') `
        -Trigger $logon -Principal $principal -Settings $settings -Force `
        -Description 'My_init_setting auto-update script (user stage). No AI involved.' | Out-Null
}

Write-Host "Registered. Logs: $dataRoot\logs\update-YYYYMMDD.log (machine), %LOCALAPPDATA%\PCManagement\logs\ (user)" -ForegroundColor Green

if (-not $RunNow) { return }

# 4. Run both stages now (initial setup of a new PC, or Start-Setup.ps1 -Update).
#    The machine stage runs as the task (SYSTEM), exactly as on schedule. A task takes no
#    per-run arguments, so force-next-run (in the admin-only data folder) makes it apply
#    even when the ring has not moved. Then the user stage runs here, as this user.
$logFile = Join-Path $dataRoot ("logs\update-{0}.log" -f (Get-Date -Format 'yyyyMMdd'))
Invoke-Step "Run task $taskPath$machineTask now and wait for it" {
    Set-Content -Path (Join-Path $dataRoot 'force-next-run') -Value (Get-Date -Format o)
    Start-ScheduledTask -TaskPath $taskPath -TaskName $machineTask
    Write-Host "Started. The first run installs every app and can take an hour. Follow it with:" -ForegroundColor Cyan
    Write-Host "  Get-Content `"$logFile`" -Tail 20 -Wait" -ForegroundColor DarkGray
    Start-Sleep -Seconds 5
    while ((Get-ScheduledTask -TaskPath $taskPath -TaskName $machineTask).State -in 'Running', 'Queued') {
        Start-Sleep -Seconds 10
    }
    if (Test-Path $logFile) { Get-Content $logFile -Tail 15 | ForEach-Object { Write-Host "  $_" -ForegroundColor DarkGray } }
    $info = Get-ScheduledTaskInfo -TaskPath $taskPath -TaskName $machineTask
    if ($info.LastTaskResult -ne 0) { throw "MachineUpdate task exited with $($info.LastTaskResult); see $logFile" }
}

# lending has no user stage; Invoke-UserUpdate.ps1 also checks the role and does nothing.
$role = ''
$statePath = Join-Path $dataRoot 'state.json'
if (Test-Path $statePath) {
    try { $role = [string](Get-Content $statePath -Raw | ConvertFrom-Json).role } catch { }
}
if ($role -eq 'lending') {
    Write-Host 'Role is lending: no user stage.' -ForegroundColor DarkGray
} else {
    Invoke-Step "Run the user stage now as $env:USERNAME" {
        & (Join-Path $binDir 'Invoke-UserUpdate.ps1') -Force
        $userLog = Join-Path $env:LOCALAPPDATA ("PCManagement\logs\user-update-{0}.log" -f (Get-Date -Format 'yyyyMMdd'))
        if (Test-Path $userLog) { Get-Content $userLog -Tail 15 | ForEach-Object { Write-Host "  $_" -ForegroundColor DarkGray } }
    }
}

Write-Host 'Done.' -ForegroundColor Green
