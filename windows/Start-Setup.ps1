# Run PowerShell as Administrator before executing this script

param(
    [switch]$Update,
    [switch]$SyncSecrets,
    [switch]$IncludeOffice,
    [switch]$IncludeLocalApps,
    [switch]$Clinic,
    [switch]$DryRun,
    [switch]$Prune,
    [switch]$Force,
    # Settings subcommands
    [switch]$ServerMode,
    [switch]$Aliases,
    [switch]$McpServers,
    [switch]$WindowsSettings,
    [switch]$Workspace
)

Set-ExecutionPolicy Bypass -Scope Process -Force

# iex (iwr ...) で実行された場合 $PSScriptRoot が空になるため、
# リポジトリ全体をダウンロードしてローカルから再実行する
if (-not $PSScriptRoot) {
    $tempDir = Join-Path $env:TEMP "My_init_setting"
    if (Test-Path $tempDir) { Remove-Item $tempDir -Recurse -Force }

    Write-Host "Downloading repository..." -ForegroundColor Yellow
    $zipPath = "$tempDir.zip"
    Invoke-WebRequest -Uri "https://github.com/Hanato238/My_init_setting/archive/refs/heads/main.zip" -OutFile $zipPath -UseBasicParsing
    Expand-Archive -Path $zipPath -DestinationPath $env:TEMP -Force
    Remove-Item $zipPath
    Rename-Item "$env:TEMP\My_init_setting-main" $tempDir

    $argList = @()
    if ($Update)          { $argList += '-Update' }
    if ($SyncSecrets)     { $argList += '-SyncSecrets' }
    if ($IncludeOffice)   { $argList += '-IncludeOffice' }
    if ($IncludeLocalApps) { $argList += '-IncludeLocalApps' }
    if ($Clinic)          { $argList += '-Clinic' }
    if ($DryRun)          { $argList += '-DryRun' }
    if ($Prune)           { $argList += '-Prune' }
    if ($Force)           { $argList += '-Force' }
    if ($ServerMode)      { $argList += '-ServerMode' }
    if ($Aliases)         { $argList += '-Aliases' }
    if ($McpServers)      { $argList += '-McpServers' }
    if ($WindowsSettings) { $argList += '-WindowsSettings' }
    if ($Workspace)       { $argList += '-Workspace' }

    Write-Host "Restarting from local copy..." -ForegroundColor Yellow
    & "$tempDir\windows\Start-Setup.ps1" @argList
    return
}

# --- Main logic ---

$results = @()
$profileFile = "$env:LOCALAPPDATA\MyInitSetting\install-profile.txt"

function Save-InstallProfile([string]$ProfileName) {
    if ($DryRun) { return }
    $dir = Split-Path $profileFile
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    Set-Content -Path $profileFile -Value $ProfileName -Encoding UTF8
}

function Add-Result([string]$Script, [string]$Status, [string]$Message) {
    $script:results += @{ Script = $Script; Status = $Status; Message = $Message }
}

function Invoke-Script([string]$Name, [string]$Path, [hashtable]$Params, [bool]$SupportsDryRun = $true, [scriptblock]$Runner = $null) {
    if ($null -eq $Params) { $Params = @{} }
    if (-not (Test-Path $Path)) {
        Add-Result $Name 'WARN' 'script not found, skipped'
        Write-Warning "Script not found, skipping: $Path"
        return
    }
    if ($DryRun -and -not $SupportsDryRun) {
        Add-Result $Name 'WARN' 'no DryRun support, skipped'
        Write-Host "`n[DRY RUN] Skipping $Name (no DryRun support)" -ForegroundColor Yellow
        return
    }
    Write-Host "`n=== Running: $Name ===" -ForegroundColor Cyan
    try {
        if ($Runner) { & $Runner } else { & $Path @Params }
        Add-Result $Name 'OK' ''
    } catch {
        Add-Result $Name 'ERR' $_.Exception.Message
        Write-Warning "Error in ${Name}: $_"
    }
}

# --- Auto-update scripts (updater\Register-Updater.ps1) ---
$updaterTaskPath = '\PCManagement\'

function Test-UpdaterRegistered {
    if (-not (Get-Command Get-ScheduledTask -ErrorAction SilentlyContinue)) { return $false }
    return [bool](Get-ScheduledTask -TaskPath $updaterTaskPath -TaskName 'MachineUpdate' -ErrorAction SilentlyContinue)
}

# Runs the machine stage task now, so it applies as SYSTEM exactly as on schedule.
# A task cannot take arguments per run, so force-next-run (in the admin-only data
# folder) tells it to apply even when the ring has not moved. Waits for the task and
# shows the tail of its log.
function Invoke-UpdaterTaskAndWait {
    $dataRoot = Join-Path $env:ProgramData 'PCManagement'
    $logFile  = Join-Path $dataRoot ("logs\update-{0}.log" -f (Get-Date -Format 'yyyyMMdd'))
    Set-Content -Path (Join-Path $dataRoot 'force-next-run') -Value (Get-Date -Format o)
    Start-ScheduledTask -TaskPath $updaterTaskPath -TaskName 'MachineUpdate'
    Write-Host "Started task ${updaterTaskPath}MachineUpdate (SYSTEM). Waiting for it to finish..." -ForegroundColor Cyan
    Start-Sleep -Seconds 5
    while ((Get-ScheduledTask -TaskPath $updaterTaskPath -TaskName 'MachineUpdate').State -in 'Running', 'Queued') {
        Start-Sleep -Seconds 10
    }
    $info = Get-ScheduledTaskInfo -TaskPath $updaterTaskPath -TaskName 'MachineUpdate'
    if (Test-Path $logFile) { Get-Content $logFile -Tail 15 | ForEach-Object { Write-Host "  $_" -ForegroundColor DarkGray } }
    if ($info.LastTaskResult -ne 0) { throw "MachineUpdate task exited with $($info.LastTaskResult); see $logFile" }
}

# Settings subcommands: when any settings switch is specified, run only those scripts
$settingsSubcommand = $ServerMode -or $Aliases -or $McpServers -or $WindowsSettings -or $Workspace
if ($settingsSubcommand) {
    # Aliases: -Clinic keeps the legacy profile. Otherwise the role / tags the machine stage
    # last applied (hosts.json); without it Set-Aliases.ps1 falls back to install-profile.txt.
    $aliasParams = @{ DryRun = $DryRun }
    if ($Clinic) {
        $aliasParams.ProfileType = 'Clinic'
    } else {
        $machineState = Join-Path $env:ProgramData 'PCManagement\state.json'
        if (Test-Path $machineState) {
            try {
                $state = Get-Content $machineState -Raw | ConvertFrom-Json
                if ([string]$state.role -in 'private', 'remote', 'lending') {
                    $aliasParams.Role = [string]$state.role
                    $aliasParams.Tags = @($state.tags | Where-Object { $_ })
                }
            } catch { }
        }
    }
    if ($ServerMode)      { Invoke-Script 'Set-ServerMode.ps1'      "$PSScriptRoot\settings\Set-ServerMode.ps1"      @{ DryRun = $DryRun } }
    if ($Aliases)         { Invoke-Script 'Set-Aliases.ps1'         "$PSScriptRoot\settings\Set-Aliases.ps1"         $aliasParams }
    if ($McpServers)      { Invoke-Script 'Set-McpServers.ps1'      "$PSScriptRoot\settings\Set-McpServers.ps1"      @{ DryRun = $DryRun } }
    if ($WindowsSettings) { Invoke-Script 'Set-WindowsSettings.ps1' "$PSScriptRoot\settings\Set-WindowsSettings.ps1" @{ DryRun = $DryRun } }
    if ($Workspace)       { Invoke-Script 'Set-Workspace.ps1'       "$PSScriptRoot\settings\Set-Workspace.ps1"       @{} -SupportsDryRun $false }

    Write-Host "`n=== Setup Summary ===" -ForegroundColor Cyan
    foreach ($r in $results) {
        $color = 'White'
        if ($r.Status -eq 'OK')   { $color = 'Green' }
        if ($r.Status -eq 'WARN') { $color = 'Yellow' }
        if ($r.Status -eq 'ERR')  { $color = 'Red' }
        $label = "[$($r.Status)]".PadRight(7)
        $msg = if ($r.Message) { "  - $($r.Message)" } else { '' }
        Write-Host "$label $($r.Script)$msg" -ForegroundColor $color
    }
    return
}

if ($Clinic) {
    Invoke-Script 'Install-Apps.ps1'        "$PSScriptRoot\installer\Install-Apps.ps1"        @{ DryRun = $DryRun; Profile = 'Clinic'; IncludeLocalApps = $IncludeLocalApps; Prune = $Prune; Force = $Force }
    Save-InstallProfile 'Clinic'
    Add-Result 'Install-Office.ps1'         'WARN' 'skipped (not required for Clinic)'
    Add-Result 'Initialize-Security.ps1'    'WARN' 'skipped (not required for Clinic)'
    Add-Result 'Setup-Wsl.ps1'              'WARN' 'skipped (not required for Clinic)'
    Invoke-Script 'Set-Aliases.ps1'         "$PSScriptRoot\settings\Set-Aliases.ps1"          @{ ProfileType = 'Clinic' } -SupportsDryRun $false
    Add-Result 'Set-McpServers.ps1'         'WARN' 'skipped (not required for Clinic)'
    Invoke-Script 'Set-WindowsSettings.ps1' "$PSScriptRoot\settings\Set-WindowsSettings.ps1"  @{ DryRun = $DryRun }
    Invoke-Script 'Set-Workspace.ps1'       "$PSScriptRoot\settings\Set-Workspace.ps1"        @{} -SupportsDryRun $false
} elseif ($Update -and (Test-UpdaterRegistered)) {
    # The auto-update scripts (updater\) are registered: run both stages now instead
    # of the old Install-Apps / Aliases / MCP sequence. The rest is not part of the
    # stages yet and runs as before.
    $machineState = Join-Path $env:ProgramData 'PCManagement\state.json'
    $updaterRole  = ''
    if (Test-Path $machineState) {
        try { $updaterRole = [string](Get-Content $machineState -Raw | ConvertFrom-Json).role } catch { }
    }
    if ($Prune)            { Add-Result 'Install-Apps.ps1 -Prune' 'WARN' 'not supported by the auto-update scripts, skipped' }
    if ($IncludeLocalApps) { Add-Result '-IncludeLocalApps' 'WARN' 'the machine stage always installs the local apps of the role' }
    if ($DryRun) {
        # -DryRun runs the stages from this checkout without touching the tasks.
        Invoke-Script 'Invoke-MachineUpdate.ps1' "$PSScriptRoot\updater\Invoke-MachineUpdate.ps1" @{ DryRun = $true; Force = $true }
    } else {
        Invoke-Script 'MachineUpdate (task)' "$PSScriptRoot\updater\Invoke-MachineUpdate.ps1" @{} -Runner { Invoke-UpdaterTaskAndWait }
    }
    Invoke-Script 'Invoke-UserUpdate.ps1' "$PSScriptRoot\updater\Invoke-UserUpdate.ps1" @{ DryRun = $DryRun; Force = $true }
    if ($updaterRole -eq 'lending') {
        Add-Result 'Initialize-Security.ps1' 'WARN' 'skipped (not required for lending)'
        Add-Result 'Setup-Wsl.ps1'           'WARN' 'skipped (not required for lending)'
    } else {
        if ($SyncSecrets) {
            Invoke-Script 'Initialize-Security.ps1' "$PSScriptRoot\installer\Initialize-Security.ps1" @{ DryRun = $DryRun }
        }
        Invoke-Script 'Setup-Wsl.ps1'        "$PSScriptRoot\installer\Setup-Wsl.ps1"           @{ Update = $true; DryRun = $DryRun }
    }
    Invoke-Script 'Set-WindowsSettings.ps1' "$PSScriptRoot\settings\Set-WindowsSettings.ps1"  @{ DryRun = $DryRun }
} elseif ($Update) {
    $savedProfile = if (Test-Path $profileFile) { (Get-Content $profileFile -Raw).Trim() } else { '' }
    $isClinic     = $savedProfile -eq 'Clinic'
    Invoke-Script 'Install-Apps.ps1'        "$PSScriptRoot\installer\Install-Apps.ps1"        @{ Update = $true; DryRun = $DryRun; Profile = $savedProfile; IncludeLocalApps = $IncludeLocalApps; Prune = $Prune; Force = $Force }
    if ($isClinic) {
        Add-Result 'Initialize-Security.ps1' 'WARN' 'skipped (not required for Clinic)'
        Add-Result 'Setup-Wsl.ps1'           'WARN' 'skipped (not required for Clinic)'
    } else {
        if ($SyncSecrets) {
            Invoke-Script 'Initialize-Security.ps1' "$PSScriptRoot\installer\Initialize-Security.ps1" @{ DryRun = $DryRun }
        }
        Invoke-Script 'Setup-Wsl.ps1'        "$PSScriptRoot\installer\Setup-Wsl.ps1"           @{ Update = $true; DryRun = $DryRun }
    }
    $aliasParams = if ($isClinic) { @{ ProfileType = 'Clinic' } } else { @{} }
    Invoke-Script 'Set-Aliases.ps1'         "$PSScriptRoot\settings\Set-Aliases.ps1"          $aliasParams -SupportsDryRun $false
    if ($isClinic) {
        Add-Result 'Set-McpServers.ps1'      'WARN' 'skipped (not required for Clinic)'
    } else {
        Invoke-Script 'Set-McpServers.ps1'   "$PSScriptRoot\settings\Set-McpServers.ps1"       @{ DryRun = $DryRun }
    }
    Invoke-Script 'Set-WindowsSettings.ps1' "$PSScriptRoot\settings\Set-WindowsSettings.ps1"  @{ DryRun = $DryRun }
} else {
    Invoke-Script 'Install-Apps.ps1'        "$PSScriptRoot\installer\Install-Apps.ps1"        @{ DryRun = $DryRun; IncludeLocalApps = $IncludeLocalApps; Prune = $Prune; Force = $Force }
    Save-InstallProfile 'Default'
    if ($IncludeOffice) {
        Invoke-Script 'Install-Office.ps1'  "$PSScriptRoot\installer\Install-Office.ps1"      @{ DryRun = $DryRun }
    } else {
        Add-Result 'Install-Office.ps1' 'WARN' 'skipped (use -IncludeOffice to install)'
    }
    if ($SyncSecrets) {
        Invoke-Script 'Initialize-Security.ps1' "$PSScriptRoot\installer\Initialize-Security.ps1" @{ DryRun = $DryRun }
    } else {
        Add-Result 'Initialize-Security.ps1' 'WARN' 'skipped (use -SyncSecrets to sync Bitwarden)'
    }
    Invoke-Script 'Setup-Wsl.ps1'           "$PSScriptRoot\installer\Setup-Wsl.ps1"           @{ DryRun = $DryRun }
    Invoke-Script 'Set-Aliases.ps1'         "$PSScriptRoot\settings\Set-Aliases.ps1"          @{} -SupportsDryRun $false
    Invoke-Script 'Set-McpServers.ps1'      "$PSScriptRoot\settings\Set-McpServers.ps1"       @{ DryRun = $DryRun }
    Invoke-Script 'Set-WindowsSettings.ps1' "$PSScriptRoot\settings\Set-WindowsSettings.ps1"  @{ DryRun = $DryRun }
    Invoke-Script 'Set-Workspace.ps1'       "$PSScriptRoot\settings\Set-Workspace.ps1"        @{} -SupportsDryRun $false
}

Write-Host "`n=== Setup Summary ===" -ForegroundColor Cyan
foreach ($r in $results) {
    $color = 'White'
    if ($r.Status -eq 'OK')   { $color = 'Green' }
    if ($r.Status -eq 'WARN') { $color = 'Yellow' }
    if ($r.Status -eq 'ERR')  { $color = 'Red' }
    $label = "[$($r.Status)]".PadRight(7)
    $msg = ''
    if ($r.Message) { $msg = "  - $($r.Message)" }
    Write-Host "$label $($r.Script)$msg" -ForegroundColor $color
}
