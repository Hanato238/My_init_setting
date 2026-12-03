function Sync-ApiKeys {
    $scriptPath = "$HOME\workspace\My_init_setting\windows\tools\Initialize-Security.ps1"
    if (Test-Path $scriptPath) {
        & $scriptPath
    } else {
        Write-Host "Error: Could not find $scriptPath" -ForegroundColor Red
    }
}
