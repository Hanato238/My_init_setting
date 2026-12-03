# Set up a client PC to reach the devcontainers on another Windows host through Orca (run once per PC,
# in a normal PowerShell as the user who runs Orca).
#
#   .\Set-OrcaClient.ps1 -HostName desktop-d55166g
#
# What it does:
#   1. ~/.ssh/config: put `Include orca-containers.conf` at the top and add a `Host winhost` entry.
#      Entries from the Include come first, so older hand-written container entries are harmless (delete them later).
#   2. Install %LOCALAPPDATA%\orca-ssh\sync.ps1, which pulls the host's ~/.ssh/orca-containers.conf
#      (written by `llm` on the host) into ~/.ssh/orca-containers.conf. On failure it keeps the previous copy.
#   3. Register a scheduled task that runs the sync at logon and every 6 hours, then run it once.
#
# Needs: this PC's public key in the host's administrators_authorized_keys, and ssh-agent holding the key
# if it has a passphrase (the sync runs without a prompt).
# Keep this file ASCII-only: Windows PowerShell 5.1 reads BOM-less files as Shift-JIS.
param(
    [Parameter(Mandatory = $true)][string]$HostName,
    [string]$HostUser = 'admin',
    [string]$IdentityFile = '~/.ssh/id_ed25519'
)
$ErrorActionPreference = 'Stop'
$utf8NoBom = New-Object Text.UTF8Encoding $false

# --- 1. ~/.ssh/config ----------------------------------------------------------
$sshDir = "$HOME\.ssh"
$config = "$sshDir\config"
if (-not (Test-Path $sshDir)) { New-Item -ItemType Directory -Path $sshDir | Out-Null }
$text = if (Test-Path $config) { [IO.File]::ReadAllText($config) } else { '' }
$orig = $text

if ($text -notmatch '(?m)^Include[ \t]+orca-containers\.conf[ \t]*\r?$') {
    $text = "Include orca-containers.conf`n`n" + $text
}
if ($text -notmatch '(?m)^Host[ \t]+winhost[ \t]*\r?$') {
    $sep  = if (-not $text.EndsWith("`n")) { "`n`n" } else { "`n" }
    $text = $text + $sep + (@(
        'Host winhost'
        "    HostName $HostName"
        "    User $HostUser"
        "    IdentityFile $IdentityFile"
        ''
    ) -join "`n")
}
if ($text -ne $orig) {
    if (Test-Path $config) { Copy-Item $config "$config.bak-$(Get-Date -Format yyyyMMdd-HHmmss)" }
    [IO.File]::WriteAllText($config, $text, $utf8NoBom)
    Write-Host "Updated $config" -ForegroundColor Green
} else {
    Write-Host "$config already set up" -ForegroundColor Yellow
}

# --- 2. sync script -------------------------------------------------------------
$syncDir = "$env:LOCALAPPDATA\orca-ssh"
$sync    = "$syncDir\sync.ps1"
if (-not (Test-Path $syncDir)) { New-Item -ItemType Directory -Path $syncDir | Out-Null }
$syncBody = @'
# Pull the host's ~/.ssh/orca-containers.conf into this PC's ~/.ssh (installed by Set-OrcaClient.ps1).
# Keeps the previous copy when the host cannot be reached.
$dest = "$HOME\.ssh\orca-containers.conf"
$log  = "$PSScriptRoot\sync.log"
$out  = & ssh -o BatchMode=yes -o ConnectTimeout=10 winhost 'type %USERPROFILE%\.ssh\orca-containers.conf' 2>&1
$code = $LASTEXITCODE
$text = ($out | ForEach-Object { "$_" }) -join "`n"
if ($code -eq 0 -and $text -match '(?m)^Host ') {
    $tmp = "$dest.tmp"
    [IO.File]::WriteAllText($tmp, $text + "`n", (New-Object Text.UTF8Encoding $false))
    Move-Item $tmp $dest -Force
    $msg = 'updated'
} else {
    $msg = "failed (exit $code): $(($text -split "`n")[0])"
}
"$(Get-Date -Format s) $msg" | Set-Content -Path $log -Encoding ascii
'@
[IO.File]::WriteAllText($sync, $syncBody, $utf8NoBom)
Write-Host "Installed $sync" -ForegroundColor Green

# --- 3. scheduled task ----------------------------------------------------------
$taskName = 'Orca SSH config sync'
$action   = New-ScheduledTaskAction -Execute 'powershell.exe' `
    -Argument "-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$sync`""
$atLogon  = New-ScheduledTaskTrigger -AtLogOn -User "$env:USERDOMAIN\$env:USERNAME"
$every6h  = New-ScheduledTaskTrigger -Once -At (Get-Date) -RepetitionInterval (New-TimeSpan -Hours 6)
$settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
try {
    Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $atLogon, $every6h -Settings $settings -Force | Out-Null
    Write-Host "Registered scheduled task '$taskName' (at logon and every 6 hours)" -ForegroundColor Green
} catch {
    Write-Warning "Could not register the scheduled task: $_"
    Write-Warning 'Run this script again from an elevated PowerShell, or run the sync by hand when containers change.'
}

# Run once now.
& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $sync
Write-Host "Sync: $(Get-Content "$syncDir\sync.log")"
if (Test-Path "$sshDir\orca-containers.conf") {
    Write-Host 'Containers:' ((Select-String -Path "$sshDir\orca-containers.conf" -Pattern '^Host (\S+)').Matches | ForEach-Object { $_.Groups[1].Value }) -ForegroundColor Green
}
