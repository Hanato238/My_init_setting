param([switch]$DryRun)

Set-ExecutionPolicy Bypass -Scope Process -Force

# No self-elevation: everything here is this user's own desktop, taskbar and HKCU, and an
# elevated copy may run as another account (a standard user elevating with an admin's
# credentials) and clear that account's instead. It also runs unattended from the user
# stage of the auto-update scripts, where a UAC prompt must not appear. Only the public
# desktop needs an administrator, so it is skipped without one.
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

# === Desktop Environment ===
Write-Host "[ Desktop Environment ]" -ForegroundColor Cyan

$shortcutFilter = { ($_.Extension -match '^\.(lnk|url)$') -and ($_.Name -notmatch '(?i)Recycle Bin|Trash') }

$userDesktop = [Environment]::GetFolderPath('Desktop')
$desktopPaths = @($userDesktop, "$HOME\Desktop") | Where-Object { $_ } | Select-Object -Unique
if ($isAdmin) {
    $publicDesktop = [Environment]::GetFolderPath('CommonDesktopDirectory')
    if (-not $publicDesktop) { $publicDesktop = 'C:\Users\Public\Desktop' }
    $desktopPaths = @($publicDesktop) + @($desktopPaths)
} else {
    Write-Host "Skipping C:\Users\Public\Desktop (needs administrator)" -ForegroundColor DarkGray
}
foreach ($path in $desktopPaths) {
    if (-not (Test-Path $path)) { continue }
    if ($DryRun) {
        Write-Host "[DRY RUN] Remove shortcuts from $path" -ForegroundColor Yellow
    } else {
        try {
            Get-ChildItem -Path $path -File | Where-Object $shortcutFilter | Remove-Item -Force -ErrorAction Stop
            Write-Host "Cleared shortcuts from $path" -ForegroundColor Green
        } catch {
            Write-Warning "Failed to clear some items in $path"
        }
    }
}

$taskbarPath = "$HOME\AppData\Roaming\Microsoft\Internet Explorer\Quick Launch\User Pinned\TaskBar"
if (Test-Path $taskbarPath) {
    if ($DryRun) {
        Write-Host "[DRY RUN] Remove shortcuts from taskbar" -ForegroundColor Yellow
    } else {
        try {
            Get-ChildItem -Path $taskbarPath -File | Where-Object $shortcutFilter | Remove-Item -Force -ErrorAction Stop
            Write-Host "Cleared shortcuts from taskbar" -ForegroundColor Green
        } catch {
            Write-Warning "Failed to clear taskbar shortcuts"
        }
    }
}

Write-Host ""

# ------------------------------------------------------------
# Taskbar: pinned apps (registry cache) & search box
# ------------------------------------------------------------
# Windows 10 1809 以降、タスクバーのピン留め状態は User Pinned\TaskBar の .lnk ではなく
# HKCU:\...\Explorer\Taskband の "Favorites" バイナリ値にキャッシュされている。
# .lnk を消してもこのキャッシュが残っている限りアイコンは消えない。
$taskbandPath = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Taskband"
if (Test-Path $taskbandPath) {
    if ($DryRun) {
        Write-Host "[DRY RUN] Clear taskbar pin cache (Taskband registry key)" -ForegroundColor Yellow
    } else {
        try {
            Remove-Item -Path $taskbandPath -Recurse -Force -ErrorAction Stop
            Write-Host "Cleared taskbar pin cache" -ForegroundColor Green
        } catch {
            Write-Warning "Failed to clear taskbar pin cache: $_"
        }
    }
}

# 検索バーを非表示 (SearchboxTaskbarMode: 0=非表示, 1=アイコンのみ, 2=検索ボックス, 3=ボックス+アイコン)
$searchPath = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Search"
if ($DryRun) {
    Write-Host "[DRY RUN] Hide taskbar search box" -ForegroundColor Yellow
} else {
    try {
        if (-not (Test-Path $searchPath)) { New-Item -Path $searchPath -Force | Out-Null }
        Set-ItemProperty -Path $searchPath -Name "SearchboxTaskbarMode" -Value 0 -Type DWord
        Write-Host "Hid taskbar search box" -ForegroundColor Green
    } catch {
        Write-Warning "Failed to hide search box: $_"
    }
}

# ------------------------------------------------------------
# Wallpaper: solid black (#000000)
# ------------------------------------------------------------
Write-Host ""
Write-Host "[ Wallpaper (Solid Black) ]" -ForegroundColor Cyan
if ($DryRun) {
    Write-Host "[DRY RUN] Set desktop wallpaper to solid black (#000000)" -ForegroundColor Yellow
} else {
    try {
        Set-ItemProperty -Path "HKCU:\Control Panel\Colors" -Name "Background" -Value "0 0 0"
        Set-ItemProperty -Path "HKCU:\Control Panel\Desktop" -Name "WallPaper" -Value ""
        Set-ItemProperty -Path "HKCU:\Control Panel\Desktop" -Name "WallpaperStyle" -Value "0"
        Set-ItemProperty -Path "HKCU:\Control Panel\Desktop" -Name "TileWallpaper" -Value "0"
        $wpKey = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Wallpapers"
        if (-not (Test-Path $wpKey)) { New-Item -Path $wpKey -Force | Out-Null }
        # BackgroundType: 0=Picture, 1=Solid color, 2=Slideshow
        Set-ItemProperty -Path $wpKey -Name "BackgroundType" -Value 1 -Type DWord

        if (-not ('DesktopWallpaperNative' -as [type])) {
            Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class DesktopWallpaperNative {
    [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern bool SystemParametersInfo(int uAction, int uParam, string lpvParam, int fuWinIni);
    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool SetSysColors(int cElements, int[] lpaElements, int[] lpaRgbValues);
}
"@
        }
        [void][DesktopWallpaperNative]::SystemParametersInfo(0x0014, 0, "", 0x03)
        [void][DesktopWallpaperNative]::SetSysColors(1, @(1), @(0))
        Write-Host "Set wallpaper to solid black (#000000)" -ForegroundColor Green
    } catch {
        Write-Warning "Failed to set solid black wallpaper: $_"
    }
}

# レジストリ変更（ピン留めキャッシュ・検索バー・壁紙）を反映させるため explorer.exe を再起動
if ($DryRun) {
    Write-Host "[DRY RUN] Restart explorer.exe to apply taskbar changes" -ForegroundColor Yellow
} else {
    Write-Host "Restarting explorer.exe to apply taskbar changes..." -ForegroundColor Cyan
    Stop-Process -Name explorer -Force -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 2
    Start-Process explorer.exe
    Start-Sleep -Seconds 2
}

# ------------------------------------------------------------
# BGInfo: apply system info on the solid black desktop & register at logon
# ------------------------------------------------------------
Write-Host ""
Write-Host "[ BGInfo ]" -ForegroundColor Cyan

function Find-BgInfoExe {
    foreach ($name in 'bginfo64', 'bginfo') {
        $cmd = Get-Command $name -ErrorAction SilentlyContinue
        if ($cmd) { return $cmd.Source }
    }
    $link = Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Links\bginfo.exe'
    if (Test-Path -LiteralPath $link) { return $link }
    $pkgRoot = Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Packages'
    if (Test-Path -LiteralPath $pkgRoot) {
        $found = Get-ChildItem -Path $pkgRoot -Directory -Filter 'Microsoft.Sysinternals.BGInfo*' -ErrorAction SilentlyContinue |
            ForEach-Object { Get-ChildItem -Path $_.FullName -Filter 'Bginfo*.exe' -Recurse -ErrorAction SilentlyContinue } |
            Sort-Object { $_.Name -notmatch '64' }, FullName | Select-Object -First 1
        if ($found) { return $found.FullName }
    }
    return $null
}

$bginfoExe = Find-BgInfoExe
if (-not $bginfoExe) {
    Write-Warning "BGInfo not found. Install Microsoft.Sysinternals.BGInfo via wingetUser first."
} else {
    $repoBgi  = Join-Path $PSScriptRoot 'bginfo.bgi'
    $localDir = Join-Path $env:LOCALAPPDATA 'PCManagement'
    $localBgi = Join-Path $localDir 'bginfo.bgi'
    $useBgi   = Test-Path -LiteralPath $repoBgi
    $bgArgs   = if ($useBgi) { "`"$localBgi`" /timer:0 /nolicprompt /silent" } else { "/timer:0 /nolicprompt /silent" }
    $runValue = "`"$bginfoExe`" $bgArgs"

    if ($DryRun) {
        if ($useBgi) { Write-Host "[DRY RUN] Copy $repoBgi -> $localBgi" -ForegroundColor Yellow }
        Write-Host "[DRY RUN] Accept BGInfo EULA (HKCU:\Software\Sysinternals\BGInfo)" -ForegroundColor Yellow
        Write-Host "[DRY RUN] Run: $runValue" -ForegroundColor Yellow
        Write-Host "[DRY RUN] Register logon Run key: HKCU:\Software\Microsoft\Windows\CurrentVersion\Run\BGInfo = $runValue" -ForegroundColor Yellow
    } else {
        try {
            foreach ($eulaKey in 'HKCU:\Software\Sysinternals\BGInfo', 'HKCU:\Software\Winternals\BGInfo') {
                if (-not (Test-Path $eulaKey)) { New-Item -Path $eulaKey -Force | Out-Null }
                Set-ItemProperty -Path $eulaKey -Name 'EulaAccepted' -Value 1 -Type DWord
            }
            if ($useBgi) {
                New-Item -ItemType Directory -Force -Path $localDir | Out-Null
                Copy-Item -LiteralPath $repoBgi -Destination $localBgi -Force
            }
            Start-Process -FilePath $bginfoExe -ArgumentList $bgArgs -Wait
            $runKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
            if (-not (Test-Path $runKey)) { New-Item -Path $runKey -Force | Out-Null }
            Set-ItemProperty -Path $runKey -Name 'BGInfo' -Value $runValue -Type String
            Write-Host "Configured BGInfo and registered logon auto-run." -ForegroundColor Green
        } catch {
            Write-Warning "Failed to configure BGInfo: $_"
        }
    }
}

Write-Host ""
Write-Host "Done: Desktop, taskbar, wallpaper & BGInfo configured." -ForegroundColor Green
