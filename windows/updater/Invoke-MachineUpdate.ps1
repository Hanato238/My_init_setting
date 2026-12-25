<#
.SYNOPSIS
    自動更新スクリプト（マシン段）。タスクスケジューラから SYSTEM で起動する
.DESCRIPTION
    1. GitHub の main から fleet/hosts.json を読み、このホストの role / ring / tags を得る
       （未登録なら何も適用せず、レポートだけ作る）
    2. ring のブランチの最新 SHA を GitHub API で取得し、state.json の前回適用 SHA・前回の全適用日時と比べる
    3. SHA が変わった・台帳の内容が変わった・前回の全適用から24時間以上経った、のいずれかなら
       archive/<sha>.zip を repo\<sha>\ に展開して適用する
         - Install-Apps.ps1 -Scope Machine（winget / choco / local）
         - Set-WindowsSettings.ps1 -Part Machine（Windows の機能の有効化）
         - remote なら Set-ServerMode.ps1（sshd が無ければ入れる）
    4. レポート JSON を作って管理サーバー（fleet/server.json の host）へ送る。送る前に outbox\ の未送信分を古い順に再送し、
       送り先が決まらないか送れなければ outbox\ に溜める
       自分が管理サーバーの host なら、適用後に Register-FleetServer.ps1 でサーバー（タスク・ダッシュボード）を最新にする
    PowerShell・Windows 標準機能・winget / choco だけで動く。LLM（AI）は使わない。
.PARAMETER DryRun
    何も変更しない。GitHub は読むが、zip は取らずにこのスクリプトがあるリポジトリのコピーで
    各スクリプトを -DryRun 実行し、レポートを画面に出す（state / outbox / ログは書かない）
.PARAMETER Force
    SHA や経過時間に関係なく適用する（Start-Setup.ps1 -Update から使う）
.NOTES
    データ置き場: C:\ProgramData\PCManagement\
      state.json  前回適用 SHA・日時・role / ring / tags（ユーザー段も読む）
      repo\<sha>\ 適用したコミットの展開先（今回と前回の2つを残す）
      bin\        タスクが起動するこのスクリプトのコピー（適用のたびに更新）
      logs\       update-YYYYMMDD.log（30日で削除）
      outbox\     未送信のレポート（次回の実行で再送する）
      config.json { "reportUrl": "" }（任意。書くと送り先をこれに固定する。空なら server.json の host の tailnet URL）
      force-next-run  あれば次の1回だけ -Force 扱い（Start-Setup.ps1 -Update が置く）
    Windows PowerShell 5.1 で動くように書いている。
#>

param(
    [switch]$DryRun,
    [switch]$Force,
    [string]$HostName = $env:COMPUTERNAME,
    [string]$DataRoot = ''   # 既定 C:\ProgramData\PCManagement
)

Set-ExecutionPolicy Bypass -Scope Process -Force
$ProgressPreference = 'SilentlyContinue'   # Invoke-WebRequest is very slow with the progress bar on 5.1
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

Import-Module (Join-Path $PSScriptRoot 'UpdaterCore.psm1') -Force

if (-not $HostName) { $HostName = [Environment]::MachineName }
# $env:ProgramData is unset off Windows (only reached by -DryRun checks on Linux).
if (-not $DataRoot) { $DataRoot = Join-Path $(if ($env:ProgramData) { $env:ProgramData } else { [IO.Path]::GetTempPath() }) 'PCManagement' }
$onWindows = $env:OS -eq 'Windows_NT'

$statePath  = Join-Path $DataRoot 'state.json'
$configPath = Join-Path $DataRoot 'config.json'
$repoRoot   = Join-Path $DataRoot 'repo'
$binDir     = Join-Path $DataRoot 'bin'
$logDir     = Join-Path $DataRoot 'logs'
$outboxDir  = Join-Path $DataRoot 'outbox'
$tmpDir     = Join-Path $DataRoot 'tmp'
$lockPath   = Join-Path $DataRoot 'update.lock'
$forcePath  = Join-Path $DataRoot 'force-next-run'   # written by Start-Setup.ps1 -Update

$now      = Get-Date
$logPath  = if ($DryRun) { $null } else { Get-LogPath $logDir 'update' $now }
$failures = @()

function Write-Log([string]$Message) { Write-UpdaterLog $logPath $Message }

function Add-Failure([string]$Step, [string]$Message) {
    $script:failures += New-Failure $Step $Message
    Write-Log "FAILED [$Step] $Message"
}

# Runs one setup script in its own PowerShell process (see Invoke-ScriptProcess),
# sending every output line (Write-Host, warnings, native command output) into the
# log. A non-zero exit code or an error starting it becomes a report failure.
function Invoke-ScriptStep([string]$Step, [string]$Path, [hashtable]$Params) {
    Write-Log "--- $Step ---"
    try {
        $code = Invoke-ScriptProcess -ScriptPath $Path -Params $Params -OnLine { param($l) Write-Log "  $l" }
        if ($code -ne 0) { Add-Failure $Step "$(Split-Path -Leaf $Path) exited with code $code" }
    } catch {
        Add-Failure $Step $_.Exception.Message
    }
}

# Data folder: SYSTEM and Administrators only, users may read. Without this, the
# default ProgramData ACL lets standard users create files under it, which SYSTEM
# would later run (bin\, repo\). Register-Updater.ps1 also resets existing children.
function Initialize-DataRoot {
    foreach ($d in $DataRoot, $logDir, $outboxDir, $repoRoot, $binDir) {
        if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Force -Path $d | Out-Null }
    }
    if ($onWindows) {
        icacls $DataRoot /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' '*S-1-5-32-545:(OI)(CI)RX' | Out-Null
    }
}

# winget is a per-user app package and is not on SYSTEM's PATH, so look it up in
# WindowsApps. Returns $null when winget is not installed.
function Get-WingetPath {
    $cmd = Get-Command winget -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    if (-not $onWindows) { return $null }
    $found = Get-ChildItem -Path "$env:ProgramFiles\WindowsApps\Microsoft.DesktopAppInstaller_*__8wekyb3d8bbwe\winget.exe" -ErrorAction SilentlyContinue |
        Sort-Object FullName | Select-Object -Last 1
    if ($found) { return $found.FullName }
    return $null
}

# tailscale.exe is not always on SYSTEM's PATH; same lookup as the setup scripts.
function Get-TailscaleExe {
    $cmd = Get-Command tailscale -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    if (-not $onWindows) { return $null }
    $exe = Join-Path $env:ProgramFiles 'Tailscale\tailscale.exe'
    if (Test-Path -LiteralPath $exe) { return $exe }
    return $null
}

# MagicDNS suffix of the tailnet (e.g. tail1234.ts.net), or $null when Tailscale is not up.
function Get-MagicDnsSuffix {
    $exe = Get-TailscaleExe
    if (-not $exe) { return $null }
    $json = (& $exe status --json 2>$null) -join "`n"
    $suffix = [string](($json | ConvertFrom-Json).MagicDNSSuffix)
    if ($suffix) { return $suffix }
    return $null
}

# Downloads archive/<sha>.zip and extracts it to repo\<sha>\ (reused if already there).
function Get-RepoSnapshot([string]$Sha) {
    $dest = Join-Path $repoRoot $Sha
    if (Test-Path -LiteralPath (Join-Path $dest 'windows\installer\Install-Apps.ps1')) { return $dest }

    if (Test-Path -LiteralPath $tmpDir) { Remove-Item -LiteralPath $tmpDir -Recurse -Force }
    New-Item -ItemType Directory -Force -Path $tmpDir | Out-Null
    $zipPath    = Join-Path $tmpDir "$Sha.zip"
    $extractDir = Join-Path $tmpDir 'x'
    Write-Log "Downloading $(Get-FleetUrl Zip -Ref $Sha)"
    Invoke-WebRequest -Uri (Get-FleetUrl Zip -Ref $Sha) -OutFile $zipPath -UseBasicParsing
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    [System.IO.Compression.ZipFile]::ExtractToDirectory($zipPath, $extractDir)
    if (Test-Path -LiteralPath $dest) { Remove-Item -LiteralPath $dest -Recurse -Force }
    Move-Item -LiteralPath (Join-Path $extractDir (Get-ZipRootName $Sha)) -Destination $dest
    Remove-Item -LiteralPath $tmpDir -Recurse -Force
    return $dest
}

# Keeps repo\<current>\ and repo\<previous>\, deletes the rest.
function Remove-OldSnapshots([string[]]$Keep) {
    foreach ($d in Get-ChildItem -LiteralPath $repoRoot -Directory -ErrorAction SilentlyContinue) {
        if ($d.Name -notin $Keep) { Remove-Item -LiteralPath $d.FullName -Recurse -Force }
    }
}

# The scheduled task runs bin\; refresh it from the applied commit so the updater
# updates itself.
function Update-UpdaterBin([string]$RepoDir) {
    foreach ($name in 'Invoke-MachineUpdate.ps1', 'Invoke-UserUpdate.ps1', 'Register-Updater.ps1', 'UpdaterCore.psm1') {
        $src = Join-Path $RepoDir "windows\updater\$name"
        if (Test-Path -LiteralPath $src) { Copy-Item -LiteralPath $src -Destination (Join-Path $binDir $name) -Force }
    }
}

function Test-RebootPending {
    if (-not $onWindows) { return $false }
    if (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') { return $true }
    if (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired') { return $true }
    $pfro = Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' -Name PendingFileRenameOperations -ErrorAction SilentlyContinue
    return [bool]($pfro -and $pfro.PendingFileRenameOperations)
}

function Get-InstalledWinget([string]$WingetPath) {
    if (-not $WingetPath) { return , @() }
    $out = Join-Path ([IO.Path]::GetTempPath()) "winget-export-$PID.json"
    if (-not $DryRun) { $out = Join-Path $DataRoot "winget-export.json" }
    try {
        & $WingetPath export -o $out --include-versions --accept-source-agreements | Out-Null
        if (-not (Test-Path -LiteralPath $out)) { throw "winget export produced no file (exit $LASTEXITCODE)" }
        return , (ConvertFrom-WingetExport (Get-Content -LiteralPath $out -Raw -Encoding UTF8))
    } finally {
        if (Test-Path -LiteralPath $out) { Remove-Item -LiteralPath $out -Force }
    }
}

function Get-InstalledChoco {
    if (-not (Get-Command choco -ErrorAction SilentlyContinue)) { return , @() }
    # choco 2.x lists local packages by default and dropped --local-only.
    $major = 0
    $ver = (choco --version) | Select-Object -First 1
    if ("$ver" -match '^(\d+)\.') { $major = [int]$Matches[1] }
    $lines = if ($major -ge 2) { choco list -r } else { choco list --local-only -r }
    return , (ConvertFrom-ChocoList @($lines))
}

# --- Main ---

if (-not $DryRun) { Initialize-DataRoot }
$lock = $null
if (-not $DryRun) {
    $lock = Enter-UpdaterLock $lockPath
    if (-not $lock) {
        Write-Log 'Another update run is in progress; exiting.'
        return
    }
}

try {
    if ($DryRun) { Write-Log '[DRY RUN] No changes will be made.' }
    Write-Log "=== Machine update start: host=$HostName ==="
    if (-not $DryRun) {
        foreach ($p in (Remove-OldLogs -LogDir $logDir -Prefix 'update' -Days 30 -Now $now)) { Write-Log "Removed old log $p" }
    }

    if (-not $DryRun -and (Test-Path -LiteralPath $forcePath)) {
        Remove-Item -LiteralPath $forcePath -Force
        $Force = $true
        Write-Log 'force-next-run found: applying regardless of SHA and time.'
    }

    $state      = Read-UpdaterState $statePath
    $appliedSha = if ($state) { [string]$state.appliedSha } else { '' }
    $entry      = $null
    $registered = $false
    $remoteSha  = ''

    # 1. Host ledger
    try {
        $hostsJson = (Invoke-WebRequest -Uri (Get-FleetUrl Hosts) -UseBasicParsing).Content
        if ($hostsJson -is [byte[]]) { $hostsJson = [Text.Encoding]::UTF8.GetString($hostsJson) }
        $entry = Get-HostEntry -Hosts ($hostsJson | ConvertFrom-Json) -HostName $HostName
        $registered = $null -ne $entry
        if ($registered) {
            Write-Log "Host entry: role=$($entry.Role) ring=$($entry.Ring) tags=$($entry.Tags -join ',')"
        } else {
            Add-Failure 'hosts' "$HostName is not registered in fleet/hosts.json; nothing was applied"
        }
    } catch {
        Add-Failure 'hosts' "Could not read fleet/hosts.json: $($_.Exception.Message)"
    }
    # fleet/server.json: which host runs the report server (always read from main, like hosts.json).
    $server = $null
    try {
        $serverJson = (Invoke-WebRequest -Uri (Get-FleetUrl Server) -UseBasicParsing).Content
        if ($serverJson -is [byte[]]) { $serverJson = [Text.Encoding]::UTF8.GetString($serverJson) }
        $server = $serverJson | ConvertFrom-Json
        if (-not (Test-FleetHostName ([string]$server.host))) { throw "invalid host '$($server.host)'" }
        if (-not $server.port) { $server | Add-Member -NotePropertyName port -NotePropertyValue 8081 -Force }
        if ([int]$server.port -lt 1 -or [int]$server.port -gt 65535) { throw "invalid port '$($server.port)'" }
    } catch {
        $server = $null
        Add-Failure 'server' "Could not read fleet/server.json: $($_.Exception.Message)"
    }

    # Report with the last known entry when the ledger could not be read.
    $reportEntry = $entry
    if (-not $reportEntry -and $state -and $state.role -and -not $registered) {
        $reportEntry = @{ Role = [string]$state.role; Ring = [string]$state.ring; Tags = @($state.tags) }
    }

    # 2. Ring head
    if ($registered) {
        try {
            $remoteSha = [string](Invoke-RestMethod -Uri (Get-FleetUrl Branch -Ref $entry.Ring) -UseBasicParsing).commit.sha
            if (-not (Test-CommitSha $remoteSha)) { throw "unexpected SHA '$remoteSha'" }
            Write-Log "Ring '$($entry.Ring)' head: $remoteSha (applied: $(if ($appliedSha) { $appliedSha } else { 'none' }))"
        } catch {
            Add-Failure 'github' "Could not get the head of '$($entry.Ring)': $($_.Exception.Message)"
            $remoteSha = ''
        }
    }

    # 3. Apply
    if ($registered -and $remoteSha) {
        $decision = Test-ApplyNeeded -State $state -RemoteSha $remoteSha -Now $now -Entry $entry -Force:$Force
        Write-Log "Decision: apply=$($decision.Apply) ($($decision.Reason))"

        if ($decision.Apply) {
            $repoDir = $null
            if ($DryRun) {
                $repoDir = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
                Write-Log "[DRY RUN] Would download $(Get-FleetUrl Zip -Ref $remoteSha) to $(Join-Path $repoRoot $remoteSha)"
                Write-Log "[DRY RUN] Running the scripts from this checkout instead: $repoDir"
            } else {
                try { $repoDir = Get-RepoSnapshot $remoteSha } catch { Add-Failure 'download' $_.Exception.Message }
            }

            if ($repoDir) {
                # SYSTEM's PATH has no winget; Install-Apps.ps1 calls it by name.
                $wingetPath = Get-WingetPath
                if ($wingetPath) {
                    $wingetDir = Split-Path -Parent $wingetPath
                    if ($env:PATH -notlike "*$wingetDir*") { $env:PATH = "$wingetDir;$env:PATH" }
                }

                $installApps = Join-Path $repoDir 'windows\installer\Install-Apps.ps1'
                $installArgs = @{ Role = $entry.Role; Tags = @($entry.Tags); Scope = 'Machine'; Update = $true; IncludeLocalApps = $true; DryRun = [bool]$DryRun }
                Invoke-ScriptStep 'install-apps' $installApps $installArgs

                # Windows optional features only; the desktop / Docker part is per user (user stage).
                $windowsSettings = Join-Path $repoDir 'windows\settings\Set-WindowsSettings.ps1'
                Invoke-ScriptStep 'windows-features' $windowsSettings @{ Part = 'Machine'; DryRun = [bool]$DryRun }

                if ($entry.Role -eq 'remote') {
                    $serverMode = Join-Path $repoDir 'windows\settings\Set-ServerMode.ps1'
                    Invoke-ScriptStep 'server-mode' $serverMode @{ Mode = 'On'; DryRun = [bool]$DryRun }
                }

                if (-not $DryRun) {
                    $previousSha = $appliedSha
                    $appliedSha  = $remoteSha
                    Save-UpdaterState -Path $statePath -State ([ordered]@{
                        appliedSha      = $remoteSha
                        lastFullApplyAt = Format-IsoTime $now
                        role            = $entry.Role
                        ring            = $entry.Ring
                        tags            = @($entry.Tags)
                        repoDir         = $repoDir
                    })
                    Update-UpdaterBin $repoDir
                    Remove-OldSnapshots @($remoteSha, $previousSha)
                    Write-Log "Applied $remoteSha"
                }
            }
        }
    }

    # 3b. Report server: only the host named in server.json. Runs every time (not only on apply)
    #     so the task, bin\ and the dashboard follow the applied commit; a failure is only reported.
    if ($server -and $HostName -ieq [string]$server.host) {
        $serverRepoDir = $null
        if ($DryRun) { $serverRepoDir = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path }
        else {
            $cur = Read-UpdaterState $statePath
            if ($cur -and $cur.repoDir -and (Test-Path -LiteralPath $cur.repoDir)) { $serverRepoDir = [string]$cur.repoDir }
        }
        $registerServer = if ($serverRepoDir) { Join-Path $serverRepoDir 'windows\fleet-server\Register-FleetServer.ps1' } else { $null }
        if ($registerServer -and (Test-Path -LiteralPath $registerServer)) {
            Invoke-ScriptStep 'fleet-server' $registerServer @{ Port = [int]$server.port; DryRun = [bool]$DryRun }
        } else {
            Add-Failure 'fleet-server' 'Register-FleetServer.ps1 not found in the applied snapshot; skipped'
        }
    }

    # 4. Report
    $winget = @(); $choco = @()
    try { $winget = Get-InstalledWinget (Get-WingetPath) } catch { Add-Failure 'inventory:winget' $_.Exception.Message }
    try { $choco  = Get-InstalledChoco } catch { Add-Failure 'inventory:choco' $_.Exception.Message }
    $reboot = $false
    try { $reboot = Test-RebootPending } catch { Write-Log "Could not check pending reboot: $_" }

    $report = New-UpdateReport -HostName $HostName -Entry $reportEntry -AppliedSha $appliedSha -Now (Get-Date) `
        -RebootPending $reboot -Winget $winget -Choco $choco -Failures $failures

    if ($DryRun) {
        Write-Log '[DRY RUN] Report (not saved):'
        Write-Host (ConvertTo-ReportJson $report)
    } else {
        # config.json's reportUrl wins; otherwise https://<server host>.<MagicDNS suffix>/api/report.
        $config = Read-UpdaterState $configPath
        $dnsSuffix = $null
        if (-not ($config -and $config.reportUrl) -and $server) {
            try { $dnsSuffix = Get-MagicDnsSuffix } catch { Write-Log "Could not get the MagicDNS suffix: $($_.Exception.Message)" }
        }
        $endpoint = Get-ReportUrl -Config $config -ServerHost $(if ($server) { [string]$server.host } else { '' }) -DnsSuffix $dnsSuffix
        if (-not $endpoint) { $endpoint = '' }

        # Resend what an earlier run could not deliver, oldest first, before the new report.
        if ($endpoint) {
            $resend = Submit-OutboxReports -OutboxDir $outboxDir -Endpoint $endpoint
            if ($resend.Sent -or $resend.Rejected -or $resend.Remaining) { Write-Log "Outbox: resent $($resend.Sent), rejected by server $($resend.Rejected) (moved to outbox\rejected), $($resend.Remaining) still waiting" }
            foreach ($w in $resend.Warnings) { Write-Log "Outbox: $w" }
        }
        $result = Submit-UpdateReport -Report $report -Endpoint $endpoint -OutboxDir $outboxDir -Now (Get-Date)
        if ($result.Sent) { Write-Log "Report sent to $endpoint" } else { Write-Log "Report kept in outbox ($($result.Reason)): $($result.Path)" }
    }
    Write-Log "=== Machine update end: failures=$(@($failures).Count) ==="
} finally {
    Exit-UpdaterLock $lock
}
