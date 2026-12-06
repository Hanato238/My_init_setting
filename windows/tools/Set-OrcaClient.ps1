# Set up a client PC to reach the devcontainers on another Windows host through Orca (run once per PC,
# in a normal PowerShell as the user who runs Orca).
#
#   .\Set-OrcaClient.ps1 -HostName desktop-d55166g
#
# What it does:
#   1. Resolve HostName to its Tailscale IPv4 (100.x.y.z) via `tailscale ip -4` unless an IP is given.
#   2. ~/.ssh/config: put `Include orca-containers.conf` at the top and ensure `Host remote` points to
#      that Tailnet IP (migrating any legacy `Host winhost` block to `Host remote`).
#      Entries from the Include come first; older hand-written container entries that jump through
#      winhost (and their Port-only blocks) are removed.
#   3. Install %LOCALAPPDATA%\orca-ssh\sync.ps1, which pulls the host's ~/.ssh/orca-containers.conf
#      (written by `llm` on the host with `ProxyJump remote`) into ~/.ssh/orca-containers.conf.
#   4. Register a scheduled task that runs the sync at logon and every 6 hours, then run it once.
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

function Resolve-TailscaleIp([string]$Target) {
    $t = $Target.Trim()
    if ($t -match '^\d{1,3}(\.\d{1,3}){3}$') { return $t }
    $tsCmd = Get-Command tailscale -ErrorAction SilentlyContinue
    $tsExe = if ($tsCmd) { $tsCmd.Source } else { Join-Path $env:ProgramFiles 'Tailscale\tailscale.exe' }
    if (-not (Test-Path -LiteralPath $tsExe)) {
        throw "tailscale.exe not found; cannot resolve Tailnet IP for '$t'. Pass a 100.x.y.z IP directly."
    }
    $resolved = (& $tsExe ip -4 $t 2>$null | Select-Object -First 1)
    if ($LASTEXITCODE -ne 0 -or -not $resolved -or $resolved.Trim() -notmatch '^\d{1,3}(\.\d{1,3}){3}$') {
        throw "Could not resolve Tailscale IPv4 for '$t'. Check Tailscale status or pass a 100.x.y.z IP directly."
    }
    return $resolved.Trim()
}

$resolvedIp = Resolve-TailscaleIp $HostName
if ($resolvedIp -ne $HostName.Trim()) {
    Write-Host "Resolved '$HostName' -> Tailscale IP $resolvedIp" -ForegroundColor Cyan
}
$HostName = $resolvedIp

# --- 1. ~/.ssh/config ----------------------------------------------------------
$sshDir = "$HOME\.ssh"
$config = "$sshDir\config"
if (-not (Test-Path $sshDir)) { New-Item -ItemType Directory -Path $sshDir | Out-Null }
$text = if (Test-Path $config) { [IO.File]::ReadAllText($config) } else { '' }
$orig = $text

if ($text -notmatch '(?m)^Include[ \t]+orca-containers\.conf[ \t]*\r?$') {
    $text = "Include orca-containers.conf`n`n" + $text
}

$remoteBlock = (@(
    'Host remote'
    "    HostName $HostName"
    "    User $HostUser"
    "    IdentityFile $IdentityFile"
    ''
) -join "`n")

$winhostPattern = '(?im)^Host[ \t]+winhost[ \t]*\r?\n(?:[ \t]+\S.*(?:\r?\n|$))*(?:[ \t]*\r?\n)*'
$remotePattern  = '(?im)^Host[ \t]+remote[ \t]*\r?\n(?:[ \t]+\S.*(?:\r?\n|$))*(?:[ \t]*\r?\n)*'

if ($text -match $remotePattern) {
    $text = [regex]::Replace($text, $winhostPattern, '')
    $text = [regex]::Replace($text, $remotePattern, ($remoteBlock + "`n"), 1)
} elseif ($text -match $winhostPattern) {
    $text = [regex]::Replace($text, $winhostPattern, ($remoteBlock + "`n"), 1)
} else {
    $sep  = if (-not $text.EndsWith("`n")) { "`n`n" } else { "`n" }
    $text = $text + $sep + $remoteBlock
}

# Drop hand-written container blocks from the winhost era (ProxyJump/ProxyCommand through winhost).
# OpenSSH reads the Include first so they are mostly shadowed, but hosts missing from the Include fall
# through to `winhost` (which no longer exists), and Orca may pick them up when it imports ~/.ssh/config.
# The Port-only `Host <alias>` blocks that went with them are dropped too.
$blockRx = '(?im)^Host[ \t]+([^\r\n]+?)[ \t]*\r?\n((?:[ \t]+\S.*(?:\r?\n|$))*)(?:[ \t]*\r?\n)*'
$legacyAliases = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
$text = [regex]::Replace($text, $blockRx, [Text.RegularExpressions.MatchEvaluator]{
    param($m)
    if ($m.Groups[2].Value -match '(?im)^[ \t]+(ProxyJump[ \t]+winhost[ \t]*$|ProxyCommand[ \t].*\bwinhost\b)') {
        foreach ($a in ($m.Groups[1].Value.Trim() -split '\s+')) { [void]$legacyAliases.Add($a) }
        return ''
    }
    return $m.Value
})
if ($legacyAliases.Count -gt 0) {
    $text = [regex]::Replace($text, $blockRx, [Text.RegularExpressions.MatchEvaluator]{
        param($m)
        $names = @($m.Groups[1].Value.Trim() -split '\s+')
        $portOnly = $m.Groups[2].Value -match '^(?:[ \t]+Port[ \t]+\d+[ \t]*(?:\r?\n|$))+$'
        if ($names.Count -eq 1 -and $legacyAliases.Contains($names[0]) -and $portOnly) { return '' }
        return $m.Value
    })
    Write-Host "Removed legacy winhost container entries: $(@($legacyAliases) -join ', ')" -ForegroundColor Yellow
}
$text = $text.TrimEnd("`r", "`n") + "`n"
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
$out  = & ssh -o BatchMode=yes -o ConnectTimeout=10 remote 'type %USERPROFILE%\.ssh\orca-containers.conf' 2>&1
$code = $LASTEXITCODE
$text = ($out | ForEach-Object { "$_" }) -join "`n"
if ($code -eq 0 -and $text -match '(?m)^Host ') {
    # Normalize legacy ProxyJump winhost -> remote until the remote host re-runs llm.
    $text = $text -replace '(?m)^([ \t]+ProxyJump[ \t]+)winhost[ \t]*$', '${1}remote'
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
# Orca keeps a snapshot of each SSH target (host, port, jump host) from when it was added and does not
# re-read ~/.ssh/config, so targets added in the winhost era keep the old route.
Write-Host 'Orca: SSH targets added before this setup keep their old host/port/jump (e.g. winhost).' -ForegroundColor Yellow
Write-Host '      Remove them in Orca and add them again from ~/.ssh/config (they should show 127.0.0.1 via remote).' -ForegroundColor Yellow
