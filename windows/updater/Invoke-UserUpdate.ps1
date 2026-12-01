<#
.SYNOPSIS
    自動更新スクリプト（ユーザー段）。ログオン時に本人の権限で起動する
.DESCRIPTION
    マシン段が最後に適用したコミット（C:\ProgramData\PCManagement\state.json と repo\<sha>\）を使い、
    private / remote のときだけ次を流す。lending では何もしない。
      - Install-Apps.ps1 -Scope User（wingetUser（Orca など本人にだけ入るアプリ）/ npm / uv / cargo、PowerShell モジュール）
      - Set-Aliases.ps1（fleet/aliases の base ＋ ロール ＋ tags で本人の $PROFILE を書き直す。管理者権限は要らない）
      - Set-McpServers.ps1
      - 初回（user-state.json が無いとき）だけ Set-WindowsSettings.ps1 -Part User（デスクトップ・タスクバー・Docker）と Set-Workspace.ps1
    マシン段と同じく、適用コミットが変わったか前回から24時間以上経ったときだけ流す。
    失敗した段があったときは、次のログオンでもう一度すべて流す。
    PowerShell と winget / npm / uv / cargo だけで動く。LLM（AI）は使わない。
.PARAMETER DryRun
    何も変更しない。このスクリプトがあるリポジトリのコピーで各スクリプトを -DryRun 実行する
.PARAMETER Force
    適用コミットや経過時間に関係なく流す（Start-Setup.ps1 -Update から使う）
.NOTES
    ログと状態は本人のプロファイルに置く（マシン段のデータ置き場は SYSTEM と管理者しか書けない）。
      %LOCALAPPDATA%\PCManagement\user-state.json
      %LOCALAPPDATA%\PCManagement\logs\user-update-YYYYMMDD.log（30日で削除）
#>

param(
    [switch]$DryRun,
    [switch]$Force,
    [string]$DataRoot = ''   # マシン段のデータ置き場。既定 C:\ProgramData\PCManagement
)

Set-ExecutionPolicy Bypass -Scope Process -Force
Import-Module (Join-Path $PSScriptRoot 'UpdaterCore.psm1') -Force

$tempBase  = [IO.Path]::GetTempPath()
if (-not $DataRoot) { $DataRoot = Join-Path $(if ($env:ProgramData) { $env:ProgramData } else { $tempBase }) 'PCManagement' }
$userRoot  = Join-Path $(if ($env:LOCALAPPDATA) { $env:LOCALAPPDATA } else { $tempBase }) 'PCManagement'

$machineStatePath = Join-Path $DataRoot 'state.json'
$userStatePath    = Join-Path $userRoot 'user-state.json'
$logDir           = Join-Path $userRoot 'logs'
$lockPath         = Join-Path $userRoot 'user-update.lock'

$now     = Get-Date
$logPath = if ($DryRun) { $null } else { Get-LogPath $logDir 'user-update' $now }
$failed  = 0

function Write-Log([string]$Message) { Write-UpdaterLog $logPath $Message }

# Runs one setup script in its own PowerShell process (see Invoke-ScriptProcess) and
# sends its output into the log.
function Invoke-ScriptStep([string]$Step, [string]$Path, [hashtable]$Params) {
    Write-Log "--- $Step ---"
    try {
        $code = Invoke-ScriptProcess -ScriptPath $Path -Params $Params -OnLine { param($l) Write-Log "  $l" }
        if ($code -ne 0) { $script:failed++; Write-Log "FAILED [$Step] $(Split-Path -Leaf $Path) exited with code $code" }
    } catch {
        $script:failed++
        Write-Log "FAILED [$Step] $($_.Exception.Message)"
    }
}

# --- Main ---

$lock = $null
if (-not $DryRun) {
    New-Item -ItemType Directory -Force -Path $logDir | Out-Null
    $lock = Enter-UpdaterLock $lockPath
    if (-not $lock) {
        Write-Log 'Another user update run is in progress; exiting.'
        return
    }
}

try {
    if ($DryRun) { Write-Log '[DRY RUN] No changes will be made.' }
    Write-Log "=== User update start: user=$env:USERNAME ==="
    if (-not $DryRun) {
        foreach ($p in (Remove-OldLogs -LogDir $logDir -Prefix 'user-update' -Days 30 -Now $now)) { Write-Log "Removed old log $p" }
    }

    $machine = Read-UpdaterState $machineStatePath
    if (-not $machine -or -not (Test-CommitSha ([string]$machine.appliedSha))) {
        Write-Log "The machine stage has not applied anything yet ($machineStatePath); nothing to do."
        return
    }
    $entry = @{ Role = [string]$machine.role; Ring = [string]$machine.ring; Tags = @($machine.tags | Where-Object { $_ }) }
    if ($entry.Role -notin 'private', 'remote') {
        Write-Log "Role '$($entry.Role)' has no user stage; nothing to do."
        return
    }

    $userState = Read-UpdaterState $userStatePath
    # No user-state.json yet = this user's first run on this PC (initial setup).
    $firstRun  = $null -eq $userState
    $decision = Test-ApplyNeeded -State $userState -RemoteSha $machine.appliedSha -Now $now -Entry $entry -Force:$Force
    Write-Log "Applied commit $($machine.appliedSha), role=$($entry.Role); decision: apply=$($decision.Apply) ($($decision.Reason))"
    if (-not $decision.Apply) { return }

    if ($DryRun) {
        $repoDir = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
        Write-Log "[DRY RUN] Running the scripts from this checkout: $repoDir"
    } else {
        $repoDir = Join-Path $DataRoot "repo\$($machine.appliedSha)"
        if (-not (Test-Path -LiteralPath (Join-Path $repoDir 'windows\installer\Install-Apps.ps1'))) {
            Write-Log "Snapshot not found: $repoDir; nothing to do."
            return
        }
    }

    $installApps = Join-Path $repoDir 'windows\installer\Install-Apps.ps1'
    $installArgs = @{ Role = $entry.Role; Tags = @($entry.Tags); Scope = 'User'; Update = $true; DryRun = [bool]$DryRun }
    Invoke-ScriptStep 'install-apps' $installApps $installArgs

    # Set-Aliases.ps1 writes only this user's $PROFILE, so it runs for every user (no elevation).
    $aliases = Join-Path $repoDir 'windows\settings\Set-Aliases.ps1'
    Invoke-ScriptStep 'aliases' $aliases @{ Role = $entry.Role; Tags = @($entry.Tags); DryRun = [bool]$DryRun }

    $mcp = Join-Path $repoDir 'windows\settings\Set-McpServers.ps1'
    Invoke-ScriptStep 'mcp-servers' $mcp @{ DryRun = [bool]$DryRun }

    # Initial setup only: clearing the desktop and taskbar pins (and restarting explorer)
    # on every run would undo what the user pins later, so these run once per user.
    if ($firstRun) {
        $windowsSettings = Join-Path $repoDir 'windows\settings\Set-WindowsSettings.ps1'
        Invoke-ScriptStep 'windows-settings' $windowsSettings @{ Part = 'User'; DryRun = [bool]$DryRun }
        $workspace = Join-Path $repoDir 'windows\settings\Set-Workspace.ps1'
        if ($DryRun) { Write-Log "[DRY RUN] Would run $workspace" } else { Invoke-ScriptStep 'workspace' $workspace @{} }
    }

    if (-not $DryRun) {
        # After a failure, leave appliedSha empty so the next logon runs everything again
        # (as 'first-run' of Test-ApplyNeeded) instead of waiting 24 hours.
        Save-UpdaterState -Path $userStatePath -State ([ordered]@{
            appliedSha      = $(if ($failed -eq 0) { [string]$machine.appliedSha } else { '' })
            lastFullApplyAt = Format-IsoTime $now
            role            = $entry.Role
            ring            = $entry.Ring
            tags            = @($entry.Tags)
        })
    }
    Write-Log "=== User update end: failures=$failed ==="
} finally {
    Exit-UpdaterLock $lock
}
