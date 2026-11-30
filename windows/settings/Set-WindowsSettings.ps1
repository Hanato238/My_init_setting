# -Part splits the run for the auto-update scripts (windows/updater/), like Install-Apps.ps1 -Scope:
#   Machine : Windows optional features (machine stage, SYSTEM)
#   User    : desktop / taskbar cleanup and Docker Desktop settings in %APPDATA% (user stage)
#   All     : both (default, as when run by hand or from Start-Setup.ps1)
param(
    [switch]$DryRun,
    [ValidateSet('Machine', 'User', 'All')][string]$Part = 'All'
)

Set-ExecutionPolicy Bypass -Scope Process -Force

# Only enabling features needs an administrator; the user part runs with the user's own rights.
if ($Part -ne 'User' -and -not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Host "Administrative privileges required. Elevating..." -ForegroundColor Yellow
    $extraArgs = " -Part $Part"
    if ($DryRun) { $extraArgs += ' -DryRun' }
    Start-Process powershell.exe -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`"$extraArgs" -Verb RunAs
    return
}

if ($Part -ne 'User') {
    # === Windows Optional Features ===
    Write-Host "[ Windows Features ]" -ForegroundColor Cyan

    $features = @(
        @{ Name = "Containers-DisposableClientVM"; Label = "Windows Sandbox" }
    )

    $needRestart = $false

    foreach ($f in $features) {
        $state = (Get-WindowsOptionalFeature -Online -FeatureName $f.Name -ErrorAction SilentlyContinue).State
        if ($state -eq "Enabled") {
            Write-Host "$($f.Label) is already enabled." -ForegroundColor Green
            continue
        }
        if ($DryRun) {
            Write-Host "[DRY RUN] Enable-WindowsOptionalFeature: $($f.Label)" -ForegroundColor Yellow
        } else {
            Write-Host "Enabling $($f.Label)..." -ForegroundColor Cyan
            $result = Enable-WindowsOptionalFeature -Online -FeatureName $f.Name -All -NoRestart
            if ($result.RestartNeeded) { $needRestart = $true }
            Write-Host "$($f.Label) enabled." -ForegroundColor Green
        }
    }

    if ($needRestart) {
        Write-Host ""
        Write-Host "[NOTICE] A restart is required for the changes to take effect." -ForegroundColor Yellow
        Write-Host "Please restart Windows and re-run Start-Setup.ps1 to continue." -ForegroundColor Yellow
    }

    Write-Host ""
}

if ($Part -ne 'Machine') {
    # === Desktop Environment & Taskbar ===
    & "$PSScriptRoot\Clear-DesktopTaskbar.ps1" -DryRun:$DryRun

    Write-Host ""

    # === Docker Desktop ===
    Write-Host "[ Docker Desktop ]" -ForegroundColor Cyan

    $dockerSettingsPath = "$env:APPDATA\Docker\settings-store.json"

    if (-not (Test-Path $dockerSettingsPath)) {
        Write-Warning "Docker Desktop settings file not found. Is Docker Desktop installed?"
    } else {
        $settings = Get-Content $dockerSettingsPath | ConvertFrom-Json

        if ($null -eq $settings.IntegratedWslDistros) {
            $settings | Add-Member -MemberType NoteProperty -Name "IntegratedWslDistros" -Value @()
        }

        $targetDistros = @("Ubuntu")
        $changed = $false
        foreach ($distro in $targetDistros) {
            if ($settings.IntegratedWslDistros -contains $distro) {
                Write-Host "$distro already in WSL Integration." -ForegroundColor Gray
                continue
            }
            if ($DryRun) {
                Write-Host "[DRY RUN] Add $distro to Docker WSL Integration" -ForegroundColor Yellow
            } else {
                $settings.IntegratedWslDistros += $distro
                Write-Host "Added $distro to WSL Integration." -ForegroundColor Green
                $changed = $true
            }
        }

        if ($changed) {
            $settings | ConvertTo-Json -Depth 10 | Set-Content $dockerSettingsPath
            Write-Host "Docker Desktop settings updated. Please restart Docker Desktop." -ForegroundColor Yellow
        }
    }

    Write-Host ""
}

Write-Host "Done: Windows settings configured ($Part)." -ForegroundColor Green
