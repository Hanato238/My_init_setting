function su { Start-Process powershell -Verb runas }

function Clear-DesktopTaskbar {
    param([switch]$DryRun)
    $scriptPath = "$HOME\workspace\My_init_setting\windows\settings\Clear-DesktopTaskbar.ps1"
    if (Test-Path $scriptPath) {
        & $scriptPath @PSBoundParameters
    } else {
        Write-Host "Error: Could not find $scriptPath" -ForegroundColor Red
    }
}

function Setup-Windows {
    param(
        [switch]$Update,
        [switch]$SyncSecrets,
        [switch]$IncludeOffice,
        [switch]$Clinic,
        [switch]$DryRun,
        [switch]$ServerMode,
        [switch]$Aliases,
        [switch]$McpServers,
        [switch]$WindowsSettings,
        [switch]$Workspace
    )
    $scriptPath = "$HOME\workspace\My_init_setting\windows\Start-Setup.ps1"
    & $scriptPath @PSBoundParameters
}
