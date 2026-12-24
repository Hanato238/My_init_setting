<#
.SYNOPSIS
    以前の版・別の版のセットアップの残りと、指定したアプリを消す（画面の「既存を消して入れ直す」「台帳にないアプリ」が呼ぶ）
.DESCRIPTION
    -SetupFiles  このセットアップ一式の以前の版を消す。何を消すかは UpdaterCore.psm1 の Get-OldSetupPlan が決める。
                   消す: \PCManagement\ のタスク（MachineUpdate / UserUpdate は直後に Register-Updater.ps1 が登録し直す。
                         FleetServer は fleet/server.json の host でない PC だけ。今の版にない名前のタスク）、
                         bin\ の今の版にないファイル、repo\ の適用中でないスナップショット、tmp\・winget-export.json、
                         旧来の Start-Setup.ps1 の %LOCALAPPDATA%\MyInitSetting\ の2ファイルと %TEMP%\My_init_setting\（iex で落としたコピー）
                   残す: logs\・outbox\・server\・config.json・state.json、ユーザー段の %LOCALAPPDATA%\PCManagement\
    -Uninstall   'manager|id' のアプリをそのマネージャーでアンインストールする（画面でチェックしたもの）
    台帳の方法での入れ直しはここでは行わない。画面が続けて Register-Updater.ps1 -RunNow を流す。
    最後に "failures=N" を出す（画面が結果の色を決めるのに使う）。PowerShell と winget / choco / npm / uv / cargo だけで動く。LLM（AI）は使わない。
.PARAMETER ListOnly
    何も変えず、-SetupFiles で消すものを Get-OldSetupPlan の形で返す（画面の確認ダイアログ用）
.PARAMETER DryRun
    何も変えず、行う内容を表示する
.NOTES
    例: .\Remove-OldSetup.ps1 -SetupFiles -DryRun
    例: .\Remove-OldSetup.ps1 -Uninstall 'choco|googlechrome', 'npm|@anthropic-ai/claude-code'
#>

param(
    [switch]$SetupFiles,
    [string[]]$Uninstall = @(),
    [switch]$ListOnly,
    [switch]$DryRun,
    [string]$DataRoot = ''   # 既定 C:\ProgramData\PCManagement
)

if ($env:OS -eq 'Windows_NT') { Set-ExecutionPolicy Bypass -Scope Process -Force }
Import-Module (Join-Path $PSScriptRoot 'UpdaterCore.psm1') -Force

# $env:ProgramData is unset off Windows (only reached by -DryRun checks on Linux).
if (-not $DataRoot) { $DataRoot = Join-Path $(if ($env:ProgramData) { $env:ProgramData } else { [IO.Path]::GetTempPath() }) 'PCManagement' }
$taskPath = '\PCManagement\'
$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$hasTasks = [bool](Get-Command Get-ScheduledTask -ErrorAction SilentlyContinue)
$script:failures = 0

function Invoke-Step([string]$Label, [scriptblock]$Action) {
    if ($DryRun) {
        Write-Host "[DRY RUN] $Label" -ForegroundColor Yellow
        return
    }
    Write-Host $Label -ForegroundColor Cyan
    try {
        & $Action
    } catch {
        $script:failures++
        Write-Warning "FAILED: $Label - $($_.Exception.Message)"
    }
}

# Reads what is on the PC and lets Get-OldSetupPlan decide.
function Get-CurrentOldSetupPlan {
    $tasks = @()
    if ($hasTasks) {
        $tasks = @(Get-ScheduledTask -TaskPath $taskPath -ErrorAction SilentlyContinue | ForEach-Object { $_.TaskName })
    }
    # The server host as this copy's fleet/server.json says (the copy being installed).
    $isServerHost = $false
    try {
        $server = Get-Content -LiteralPath (Join-Path $repoRoot 'fleet\server.json') -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json
        $isServerHost = [bool]($env:COMPUTERNAME -and [string]$server.host -ieq $env:COMPUTERNAME)
    } catch { }
    $names = { param($Dir) if (Test-Path -LiteralPath $Dir) { @(Get-ChildItem -LiteralPath $Dir -Force -ErrorAction SilentlyContinue | ForEach-Object { $_.Name }) } else { @() } }
    $state = Read-UpdaterState (Join-Path $DataRoot 'state.json')
    $applied = if ($state) { [string]$state.appliedSha } else { '' }

    $legacy = @()
    if ($env:LOCALAPPDATA) {
        foreach ($f in 'install-profile.txt', 'installed-manifest.json') { $legacy += Join-Path $env:LOCALAPPDATA "MyInitSetting\$f" }
    }
    if ($env:TEMP) { $legacy += (Join-Path $env:TEMP 'My_init_setting'), (Join-Path $env:TEMP 'My_init_setting.zip') }
    $legacy = @($legacy | Where-Object { Test-Path -LiteralPath $_ })

    $plan = Get-OldSetupPlan -Tasks $tasks -IsServerHost $isServerHost -DataRoot $DataRoot `
        -BinItems (& $names (Join-Path $DataRoot 'bin')) -RepoItems (& $names (Join-Path $DataRoot 'repo')) -AppliedSha $applied `
        -DataItems (& $names $DataRoot) -LegacyPaths $legacy -RepoRoot $repoRoot
    foreach ($item in $plan) { $item }   # one item per output object
}

# update.lock is held while a machine stage runs; removing its tasks and files then would break it.
function Test-MachineStageLocked {
    $path = Join-Path $DataRoot 'update.lock'
    if (-not (Test-Path -LiteralPath $path)) { return $false }
    try {
        $fs = [System.IO.File]::Open($path, 'Open', 'Read', 'ReadWrite')
        $fs.Dispose()
        return $false
    } catch [System.IO.IOException] {
        return $true
    } catch {
        return $false
    }
}

if ($ListOnly) {
    if ($SetupFiles) { return Get-CurrentOldSetupPlan }
    return
}

# Same PATH refresh as Install-Apps.ps1, so npm (nvm), cargo and uv tools are found.
function Update-SessionPath {
    if ($env:OS -ne 'Windows_NT') { return }
    $env:PATH = '{0};{1}' -f [Environment]::GetEnvironmentVariable('PATH', 'Machine'), [Environment]::GetEnvironmentVariable('PATH', 'User')
    foreach ($extra in @((Join-Path $env:LOCALAPPDATA 'Author Software\nvm\shims'), (Join-Path $env:LOCALAPPDATA 'Author Software\nvm'),
            (Join-Path $env:USERPROFILE '.cargo\bin'), (Join-Path $env:USERPROFILE '.local\bin'))) {
        if ((Test-Path -LiteralPath $extra) -and ($env:PATH -notlike "*$extra*")) { $env:PATH = "$extra;$env:PATH" }
    }
}

# winget is a per-user app package; fall back to WindowsApps like the machine stage.
function Resolve-ToolPath([string]$Name) {
    $cmd = Get-Command $Name -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    if ($Name -eq 'winget' -and $env:ProgramFiles) {
        $found = Get-ChildItem -Path "$env:ProgramFiles\WindowsApps\Microsoft.DesktopAppInstaller_*__8wekyb3d8bbwe\winget.exe" -ErrorAction SilentlyContinue |
            Sort-Object FullName | Select-Object -Last 1
        if ($found) { return $found.FullName }
    }
    return $null
}

Write-Host "=== Remove old setup start: host=$env:COMPUTERNAME ===" -ForegroundColor Cyan
if ($DryRun) { Write-Host '[DRY RUN] No changes will be made.' -ForegroundColor Yellow }

# 1. Earlier / different copy of this setup.
if ($SetupFiles) {
    if (Test-MachineStageLocked) {
        $script:failures++
        Write-Warning 'FAILED: the machine stage is running (update.lock is held); nothing of the setup was removed. Try again when it has finished.'
    } else {
        $plan = @(Get-CurrentOldSetupPlan)
        if ($plan.Count -eq 0) { Write-Host 'No earlier setup files or tasks to remove.' -ForegroundColor DarkGray }
        foreach ($item in $plan) {
            if ($item.Kind -eq 'task') {
                $name = $item.Target
                Invoke-Step "Unregister task $taskPath$name ($($item.Reason))" {
                    Stop-ScheduledTask -TaskPath $taskPath -TaskName $name -ErrorAction SilentlyContinue
                    Unregister-ScheduledTask -TaskPath $taskPath -TaskName $name -Confirm:$false -ErrorAction Stop
                }
            } else {
                $target = $item.Target
                Invoke-Step "Remove $target ($($item.Reason))" { Remove-Item -LiteralPath $target -Recurse -Force -ErrorAction Stop }
            }
        }
        # The old Start-Setup.ps1 folder goes when nothing else is left in it.
        if ($env:LOCALAPPDATA) {
            $legacyDir = Join-Path $env:LOCALAPPDATA 'MyInitSetting'
            if (Test-Path -LiteralPath $legacyDir) {
                # Under -DryRun the two files are still there; count them as gone.
                $leftover = @(Get-ChildItem -LiteralPath $legacyDir -Force | Where-Object { -not ($DryRun -and $_.Name -in 'install-profile.txt', 'installed-manifest.json') })
                if ($leftover.Count -eq 0) { Invoke-Step "Remove empty folder $legacyDir" { Remove-Item -LiteralPath $legacyDir -Force -ErrorAction Stop } }
            }
        }
        Write-Host "Kept: $DataRoot\logs, outbox, server, config.json, state.json" -ForegroundColor DarkGray
    }
}

# 2. Packages the user ticked on the screen (conflicting ways of a ledger app, or apps not in the ledger).
if (@($Uninstall).Count -gt 0) {
    if (-not $DryRun) { Update-SessionPath }
    foreach ($ref in @($Uninstall | Where-Object { $_ })) {
        try {
            $pkg = ConvertFrom-PackageRef $ref
            $cmd = Get-UninstallCommand $pkg.Manager $pkg.Id
        } catch {
            $script:failures++
            Write-Warning "FAILED: $($_.Exception.Message)"
            continue
        }
        $label = "Uninstall $($pkg.Id) ($($pkg.Manager)): $($cmd.Exe) $($cmd.Arguments -join ' ')"
        if ($DryRun) { Write-Host "[DRY RUN] $label" -ForegroundColor Yellow; continue }
        $exe = Resolve-ToolPath $cmd.Exe
        if (-not $exe) {
            $script:failures++
            Write-Warning "FAILED: $($cmd.Exe) not found; $($pkg.Id) was not uninstalled."
            continue
        }
        Write-Host $label -ForegroundColor Cyan
        $arguments = $cmd.Arguments
        & $exe @arguments
        $code = $LASTEXITCODE
        # winget: APPINSTALLER_CLI_ERROR_NO_APPLICATIONS_FOUND (already gone) is not a failure.
        if ($code -eq 0 -or ($cmd.Exe -eq 'winget' -and $code -eq -1978335212)) {
            Write-Host "Uninstalled $($pkg.Id) ($($pkg.Manager))." -ForegroundColor Green
        } else {
            $script:failures++
            Write-Warning "FAILED: $($cmd.Exe) exited with $code for $($pkg.Id)."
        }
    }
}

Write-Host "=== Remove old setup end: failures=$($script:failures) ===" -ForegroundColor Cyan
