param([string]$ProfileType = '')

Set-ExecutionPolicy Bypass -Scope Process -Force

if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Host "Administrative privileges required. Elevating..." -ForegroundColor Yellow
    Start-Process powershell.exe -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`"" -Verb RunAs
    return
}

Write-Host "Running with administrative privileges..." -ForegroundColor Green

$profilePath = $PROFILE

# ------------------------------------------------------------
# Step 1: reset the old $PROFILE
#   Back up the current profile (keep 3 generations), then start
#   from an empty file. Every write below happens after this reset.
# ------------------------------------------------------------
$profileDir = Split-Path -Parent $profilePath
if ($profileDir -and -not (Test-Path -Path $profileDir -PathType Container)) {
    New-Item -Path $profileDir -ItemType Directory -Force | Out-Null
}

if (Test-Path "$profilePath.bak.2") { Move-Item "$profilePath.bak.2" "$profilePath.bak.3" -Force }
if (Test-Path "$profilePath.bak")   { Move-Item "$profilePath.bak"   "$profilePath.bak.2" -Force }
if (Test-Path $profilePath)         { Copy-Item $profilePath "$profilePath.bak" -Force }

# Recreate an empty profile (discards any previous content)
New-Item -Path $profilePath -ItemType File -Force | Out-Null

Write-Host "Profile reset. Previous version backed up to $profilePath.bak" -ForegroundColor Green

# ------------------------------------------------------------
# Step 2: build and write the profile content
# ------------------------------------------------------------
$markerStart = "# === MANAGED BY Set-Aliases.ps1 - REGENERATED ON EVERY RUN, DO NOT EDIT ==="
$markerEnd = "# === END MANAGED SECTION ==="

# Part 1: aliases and URL shortcuts (double-quote heredoc; $ escaped as `$)
$part1 = @"
`$OutputEncoding = [System.Text.Encoding]::UTF8
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

`$workspace = "`$env:USERPROFILE\workspace"
Set-Location `$workspace

function su { Start-Process powershell -Verb runas }
Set-Alias -Name "chrome"         -Value "C:\Program Files\Google\Chrome\Application\chrome.exe"
Set-Alias -Name "line"           -Value "`$env:USERPROFILE\AppData\Local\LINE\bin\LineLauncher.exe"
Set-Alias -Name "zoom"           -Value "C:\Program Files\Zoom\bin\Zoom.exe"
Set-Alias -Name "telegram"       -Value "`$env:USERPROFILE\AppData\Roaming\Telegram Desktop\Telegram.exe"
Set-Alias -Name "vpn"            -Value "C:\Program Files (x86)\ExpressVPN\expressvpn-ui\ExpressVPN.exe"
Set-Alias -Name "docker-desktop" -Value "C:\Program Files\Docker\Docker\Docker Desktop.exe"
Set-Alias -Name "git-bash"       -Value "C:\Program Files\Git\git-bash.exe"
Set-Alias -Name "vim"            -Value "C:\Program Files\Vim\vim92\vim.exe"
Set-Alias -Name "ubuntu"         -Value "`$env:USERPROFILE\AppData\Local\Microsoft\WindowsApps\ubuntu2404.exe"
Set-Alias -Name "powertoys"      -Value "C:\Program Files\PowerToys\PowerToys.exe"
Set-Alias -Name "bitwarden"      -Value "`$env:USERPROFILE\AppData\Local\Programs\Bitwarden\Bitwarden.exe"
Set-Alias -Name "spacedesk"      -Value "C:\Program Files\datronicsoft\spacedesk\spacedeskConsole.exe"
Set-Alias -Name "gemini"         -Value "`$env:USERPROFILE\AppData\Roaming\npm\gemini.ps1"
Set-Alias -Name "orca"           -Value "`$env:USERPROFILE\AppData\Local\Programs\orca\Orca.exe"

Set-Alias -Name "powerpoint" -Value "C:\Program Files\Microsoft Office\root\Office16\POWERPNT.EXE"
Set-Alias -Name "word"       -Value "C:\Program Files\Microsoft Office\root\Office16\WINWORD.EXE"
Set-Alias -Name "excel"      -Value "C:\Program Files\Microsoft Office\root\Office16\EXCEL.EXE"
Set-Alias -Name "onenote"    -Value "C:\Program Files\Microsoft Office\root\Office16\ONENOTE.EXE"
Set-Alias -Name "outlook"    -Value "C:\Program Files\Microsoft Office\root\Office16\OUTLOOK.EXE"

function chatgpt      { & chrome 'https://chat.openai.com/' }
function gemini-chrome { & chrome 'https://gemini.google.com/app?utm_source=app_launcher&utm_medium=owned&utm_campaign=base_all' }
function claude-chrome { & chrome 'https://claude.ai/' }
function pplx-chrome  { & chrome 'https://www.perplexity.ai/' }
function nlm-chrome   { & chrome 'https://notebooklm.google.com/' }
function hf-chrome    { & chrome 'https://huggingface.co/' }
function context7     { Start-Process 'https://context7.com/dashboard' }
function grepo        { & chrome 'https://github.com/' }
function crepo        { & chrome 'https://community.chocolatey.org/packages' }
function wrepo        { & chrome 'https://winstall.app/' }
function tailnet      { & chrome 'https://login.tailscale.com/admin' }
function vercel       { & chrome 'https://vercel.com/' }
function gwsc         { & chrome 'https://admin.google.com/' }
function gdrive       { & chrome 'https://drive.google.com/drive/' }
function gmail        { & chrome 'https://mail.google.com/mail/u/0/?tab=rm&ogbl#inbox' }
function gcp          { & chrome 'https://console.cloud.google.com/welcome?hl=ja' }
function gai          { & chrome 'https://aistudio.google.com/app/prompts/new_chat' }
function linedev      { & chrome 'https://developers.line.biz/console/' }
function lineoam      { & chrome 'https://manager.line.biz/' }
function openai       { & chrome 'https://platform.openai.com/settings/organization/general' }
function phantomjs    { & chrome 'https://dashboard.phantomjscloud.com/dash.html' }
function tencentc     { & chrome 'https://www.tencentcloud.com/' }
function rainio       { & chrome 'https://app.raindrop.io/my/0' }
function youtube      { & chrome 'https://www.youtube.com/' }
function qq           { & chrome 'https://www.e-igakukai.jp/user_service/kaiin_portal/home/home.htm' }
function mf           { & chrome 'https://moneyforward.com/' }
function oe           { & chrome 'https://www.openevidence.com/' }
function keepa        { & chrome 'https://keepa.com/#!' }
function asc          { & chrome 'https://sellercentral.amazon.co.jp/home' }
function cyteki       { & chrome 'https://cyteki.com/Login' }

Set-Alias -Name "vectra"    -Value "C:\Vectra\bin\vectra.exe"
Set-Alias -Name "dbManager" -Value "C:\Program Files\Canfield Scientific Inc\DbManager\bin\dbmanager.exe"
function vectraDb { & explorer "C:\ProgramData\Canfield\Databases\HairMetrixDB" }
"@

$part1Clinic = @"
`$OutputEncoding = [System.Text.Encoding]::UTF8
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

`$workspace = "`$env:USERPROFILE\workspace"
Set-Location `$workspace

function su { Start-Process powershell -Verb runas }
Set-Alias -Name "chrome"    -Value "C:\Program Files\Google\Chrome\Application\chrome.exe"
Set-Alias -Name "vscode"    -Value "`$env:USERPROFILE\AppData\Local\Programs\Microsoft VS Code\Code.exe"
Set-Alias -Name "vpn"       -Value "C:\Program Files (x86)\ExpressVPN\expressvpn-ui\ExpressVPN.exe"
Set-Alias -Name "git-bash"  -Value "C:\Program Files\Git\git-bash.exe"
Set-Alias -Name "vim"       -Value "C:\Program Files\Vim\vim92\vim.exe"
Set-Alias -Name "powertoys" -Value "C:\Program Files\PowerToys\PowerToys.exe"
Set-Alias -Name "vectra"    -Value "C:\Vectra\bin\vectra.exe"
Set-Alias -Name "dbManager" -Value "C:\Program Files\Canfield Scientific Inc\DbManager\bin\dbmanager.exe"

function vectraDb { & explorer "C:\ProgramData\Canfield\Databases\HairMetrixDB" }
function gdrive   { & chrome 'https://drive.google.com/drive/' }
function gmail    { & chrome 'https://mail.google.com/mail/u/0/?tab=rm&ogbl#inbox' }
function qq       { & chrome 'https://www.e-igakukai.jp/user_service/kaiin_portal/home/home.htm' }
function oe       { & chrome 'https://www.openevidence.com/' }
"@

# Part 2: function definitions (single-quote heredoc; $ is literal - correct for profile runtime)
$part2 = @'

function Load-SecretEnvironment {
    if (Get-Module -ListAvailable Microsoft.PowerShell.SecretStore) {
        Get-SecretInfo -Vault LocalStore -ErrorAction SilentlyContinue | ForEach-Object {
            $name = $_.Name
            $val = Get-Secret -Name $name -AsPlainText -ErrorAction SilentlyContinue
            if ($val) { Set-Content -Path "Env:\$name" -Value $val }
        }
    }
}

Load-SecretEnvironment

function Sync-ApiKeys {
    $scriptPath = "$HOME\workspace\My_init_setting\windows\installer\Initialize-Security.ps1"
    if (Test-Path $scriptPath) {
        & $scriptPath
    } else {
        Write-Host "Error: Could not find $scriptPath" -ForegroundColor Red
    }
}

function Clear-DesktopTaskbar {
    param([switch]$DryRun)
    $scriptPath = "$HOME\workspace\My_init_setting\windows\settings\Clear-DesktopTaskbar.ps1"
    if (Test-Path $scriptPath) {
        & $scriptPath @PSBoundParameters
    } else {
        Write-Host "Error: Could not find $scriptPath" -ForegroundColor Red
    }
}

function Set-ServerMode {
    param([switch]$DryRun)
    $scriptPath = "$HOME\workspace\My_init_setting\windows\settings\Set-ServerMode.ps1"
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

function Get-SbxSandboxes {
    # If the sbx daemon is not running, messages like "Starting ..." get mixed into stdout,
    # causing ConvertFrom-Json to fail. Extract only from the line where JSON starts.
    $sbxRaw = @(sbx ls --json 2>$null)
    $jsonStartLine = $sbxRaw | Where-Object { $_ -match '^\s*[\{\[]' } | Select-Object -First 1
    if (-not $jsonStartLine) { return @() }
    $startIndex = [array]::IndexOf($sbxRaw, $jsonStartLine)
    $sbxJson = ($sbxRaw[$startIndex..($sbxRaw.Count - 1)]) -join "`n"
    try {
        return @((ConvertFrom-Json $sbxJson).sandboxes)
    } catch {
        Write-Warning "Failed to parse output of sbx ls --json: $_"
        return @()
    }
}

function Initialize-DevcontainerSsh {
    # Pick the host port for the sshd that claude-base runs in a devcontainer (for Orca SSH worktrees)
    # and keep it in ~/.ssh/config as `Host <dir, lowercased>`. That Port is the ledger: once written, the
    # same number is reused on every run, so Orca's settings never change.
    # Applies when docker-compose.yml publishes "127.0.0.1:${SSH_PORT:-}:2222", or extends .container/base.yml (which does).
    # The sshd takes node with an empty password and no keys: the port is published on 127.0.0.1 only,
    # so only host processes (which can docker exec anyway) reach it. Its host key is regenerated on
    # every start, so the entry skips host key checking.
    # Returns the port, or $null when there is none (compose then lets Docker pick a free one).
    param([Parameter(Mandatory = $true)][string]$TargetDir)

    $compose = Join-Path $TargetDir '.devcontainer\docker-compose.yml'
    if (-not (Test-Path $compose)) { return $null }
    # Children extend .container/base.yml, which publishes the port, so an extends of it counts too.
    $composeText = Get-Content -Raw $compose
    if ($composeText -notmatch '127\.0\.0\.1:\$\{SSH_PORT[^}]*\}:2222' -and $composeText -notmatch 'container[/\\]base\.yml') { return $null }

    $sshDir = "$HOME\.ssh"
    if (-not (Test-Path $sshDir)) { New-Item -ItemType Directory -Path $sshDir | Out-Null }

    $alias   = (Get-Item $TargetDir).Name.ToLower()
    $config  = "$sshDir\config"
    $current = if (Test-Path $config) { Get-Content -Raw $config } else { '' }

    # Earlier versions named the entry `<alias>-dev`; rename it in place so its Port carries over.
    $legacyName = "(?m)^Host[ \t]+$([regex]::Escape("$alias-dev"))[ \t]*$"
    if ($current -notmatch "(?m)^\s*Host\s+(.*\s)?$([regex]::Escape($alias))(\s|$)" -and $current -match $legacyName) {
        $current = [regex]::Replace($current, $legacyName, "Host $alias")
        [IO.File]::WriteAllText($config, $current, (New-Object Text.UTF8Encoding $false))
        Write-Host "Renamed 'Host $alias-dev' to 'Host $alias' in $config" -ForegroundColor Green
        Write-Host "Orca: remove the SSH target '$alias-dev' and add '$alias'" -ForegroundColor Yellow
    }

    $blockPattern = "(?m)^Host[ \t]+$([regex]::Escape($alias))[ \t]*\r?\n(?:[ \t]+\S.*(?:\r?\n|$))*(?:[ \t]*\r?\n)*"
    $old = [regex]::Match($current, $blockPattern)
    if ($old.Success -and $old.Value -notmatch 'devcontainer_ed25519') {
        if ($old.Value -match '(?m)^[ \t]+Port[ \t]+(\d+)') { return [int]$Matches[1] }
        Write-Warning "'Host $alias' in $config has no Port; sshd gets a random port this time"
        return $null
    }
    if ($old.Success) {
        # An entry written by the old key-based setup is replaced (with a newly assigned port).
        $current = $current.Remove($old.Index, $old.Length).TrimEnd() + "`n"
        if (-not $current.Trim()) { $current = '' }
    } elseif ($current -match "(?m)^\s*Host\s+(.*\s)?$([regex]::Escape($alias))(\s|$)") {
        Write-Warning "'$alias' is part of a multi-host entry in $config; sshd gets a random port this time"
        return $null
    }

    # New port: start from a hash of the alias in 2200-2299 and skip numbers that other Host entries
    # use or that something already listens on.
    $used = @{}
    foreach ($m in [regex]::Matches($current, '(?m)^[ \t]+Port[ \t]+(\d+)')) { $used[[int]$m.Groups[1].Value] = $true }
    try {
        Get-NetTCPConnection -State Listen -ErrorAction Stop | ForEach-Object { $used[[int]$_.LocalPort] = $true }
    } catch {}
    $hash  = [Security.Cryptography.MD5]::Create().ComputeHash([Text.Encoding]::UTF8.GetBytes($alias))
    $port  = $null
    for ($i = 0; $i -lt 100; $i++) {
        $candidate = 2200 + (($hash[0] + $i) % 100)
        if (-not $used.ContainsKey($candidate)) { $port = $candidate; break }
    }
    if (-not $port) {
        Write-Warning 'No free port in 2200-2299; sshd gets a random port this time'
        return $null
    }

    # Separate the new entry with a blank line even when the file lacks a trailing newline.
    $separator = if (-not $current) { '' } elseif ($current.EndsWith("`n")) { "`n" } else { "`n`n" }
    $block = $separator + (@(
        "Host $alias"
        '    HostName 127.0.0.1'
        "    Port $port"
        '    User node'
        '    PreferredAuthentications none,password'
        '    StrictHostKeyChecking no'
        '    UserKnownHostsFile NUL'
        '    LogLevel ERROR'
        ''
    ) -join "`n")
    [IO.File]::WriteAllText($config, $current + $block, (New-Object Text.UTF8Encoding $false))
    Write-Host "Added 'Host $alias' to $config" -ForegroundColor Green
    Write-Host "Orca: add SSH target '$alias', open /workspace, and create worktrees under /workspace/.worktrees" -ForegroundColor Yellow
    return $port
}

function Export-OrcaClientSshConfig {
    # Write ~/.ssh/orca-containers.conf for other PCs that reach the containers through this host
    # (Orca's jump host). Each client pulls it with `ssh winhost` (Set-OrcaClient.ps1) and Includes it.
    # Source: the `Host <alias>` entries Initialize-DevcontainerSsh keeps in ~/.ssh/config
    # (HostName 127.0.0.1, User node, Port N). The file holds host names and ports, so keep it out of git.
    $config = "$HOME\.ssh\config"
    $out    = "$HOME\.ssh\orca-containers.conf"
    if (-not (Test-Path $config)) { return }

    $text  = Get-Content -Raw $config
    $hosts = foreach ($m in [regex]::Matches($text, '(?m)^Host[ \t]+(\S+)[ \t]*\r?\n((?:[ \t]+\S.*(?:\r?\n|$))*)')) {
        $alias = $m.Groups[1].Value
        $body  = $m.Groups[2].Value
        if ($body -notmatch '(?m)^[ \t]+HostName[ \t]+127\.0\.0\.1[ \t]*$') { continue }
        if ($body -notmatch '(?m)^[ \t]+User[ \t]+node[ \t]*$') { continue }
        if ($body -notmatch '(?m)^[ \t]+Port[ \t]+(\d+)') { continue }
        [pscustomobject]@{ Alias = $alias; Port = [int]$Matches[1] }
    }

    $lines = @("# Generated by llm on $env:COMPUTERNAME. Do not edit; edit the host's ~/.ssh/config instead.")
    foreach ($h in ($hosts | Sort-Object Alias)) {
        $lines += @(
            ''
            "Host $($h.Alias)"
            '    HostName 127.0.0.1'
            "    Port $($h.Port)"
            '    User node'
            '    ProxyJump winhost'
            '    PreferredAuthentications none,password'
            '    StrictHostKeyChecking no'
            '    UserKnownHostsFile NUL'
            '    LogLevel ERROR'
        )
    }
    $new = ($lines -join "`n") + "`n"

    $old = if (Test-Path $out) { Get-Content -Raw $out } else { '' }
    if ($old -eq $new) { return }
    [IO.File]::WriteAllText($out, $new, (New-Object Text.UTF8Encoding $false))
    Write-Host "Updated $out ($(@($hosts).Count) containers; clients pick it up on their next sync)" -ForegroundColor Green
}

function llm {
    param(
        [Parameter(Position=0)]
        [string]$Directory = '.',
        [switch]$AsHost,
        [switch]$Rebuild,
        [switch]$Sbx,
        [Parameter(ValueFromRemainingArguments = $true)]
        [string[]]$Rest
    )

    if ($Sbx) {
        $cols    = [Console]::WindowWidth
        $rows    = [Console]::WindowHeight
        $sbxDir  = (Get-Item $Directory).FullName
        $dirName = (Get-Item $sbxDir).Name.ToLower() -replace '[^a-z0-9.+\-]', '-'
        $sbxName = "claude-$dirName"
        $sbxList = Get-SbxSandboxes
        if (($sbxList | Where-Object { $_.name -eq $sbxName }).Count -eq 0) {
            Write-Host "Creating sandbox $sbxName..." -ForegroundColor Cyan
            sbx create -q --name $sbxName claude $sbxDir
            if ($LASTEXITCODE -ne 0) { Write-Error 'Failed to create sandbox'; return }
        }
        $sbxWorkdir = '/' + $sbxDir[0].ToString().ToLower() + ($sbxDir.Substring(2) -replace '\\', '/')
        sbx exec -it -e "TERM=xterm-256color" -e "COLUMNS=$cols" -e "LINES=$rows" -w $sbxWorkdir $sbxName claude --permission-mode auto @Rest
        return
    }

    if ($AsHost) {
        $exe = Get-Command claude -CommandType Application -ErrorAction SilentlyContinue |
               Select-Object -First 1 -ExpandProperty Source
        if (-not $exe) { Write-Error 'claude not found on host'; return }
        & $exe @Rest
        return
    }

    $targetDir = (Get-Item $Directory).FullName

    if (Test-Path (Join-Path $targetDir '.devcontainer') -PathType Container) {
        $compose   = Join-Path $targetDir '.devcontainer\docker-compose.yml'
        $container = (Get-Item $targetDir).Name
        $sshPort   = Initialize-DevcontainerSsh -TargetDir $targetDir
        try { Export-OrcaClientSshConfig } catch { Write-Warning "Could not write orca-containers.conf: $_" }

        # compose publishes sshd on 127.0.0.1:${SSH_PORT:-}; an empty value lets Docker pick a free port.
        $prevSshPort  = $env:SSH_PORT
        $env:SSH_PORT = if ($sshPort) { "$sshPort" } else { '' }
        try {
            $status = docker inspect --format '{{.State.Status}}' $container 2>$null

            # Started without llm (e.g. VS Code) -> sshd sits on a random port; recreate it on the assigned one.
            if ($status -eq 'running' -and $sshPort -and -not $Rebuild) {
                $published = @(docker port $container 2222/tcp 2>$null)
                if ($published -notcontains "127.0.0.1:$sshPort") {
                    Write-Warning "$container publishes sshd on '$($published -join ', ')', not 127.0.0.1:$sshPort; recreating"
                    $status = 'port-mismatch'
                }
            }

            if ($Rebuild) {
                Write-Host "Rebuilding container..." -ForegroundColor Cyan
                docker compose -f $compose up --build -d
                if ($LASTEXITCODE -ne 0) { Write-Error 'Failed to rebuild container'; return }

                $ready = $false
                for ($i = 0; $i -lt 30; $i++) {
                    $status = docker inspect --format '{{.State.Status}}' $container 2>$null
                    if ($status -eq 'running') { $ready = $true; break }
                    Start-Sleep -Seconds 2
                }
                if (-not $ready) {
                    Write-Error "$container did not start"
                    docker compose -f $compose logs node
                    return
                }
            } elseif ($status -ne 'running') {
                Write-Host "Starting container..." -ForegroundColor Cyan
                docker compose -f $compose up -d
                if ($LASTEXITCODE -ne 0) { Write-Error 'Failed to start container'; return }

                $ready = $false
                for ($i = 0; $i -lt 30; $i++) {
                    $status = docker inspect --format '{{.State.Status}}' $container 2>$null
                    if ($status -eq 'running') { $ready = $true; break }
                    Start-Sleep -Seconds 2
                }
                if (-not $ready) {
                    Write-Error "$container did not start"
                    docker compose -f $compose logs node
                    return
                }
            } else {
                Write-Host "Container already running ($container)" -ForegroundColor Green
            }
        } finally {
            $env:SSH_PORT = $prevSshPort
        }

        docker exec -it $container zellij @Rest
        return
    }

    Write-Error "$targetDir\.devcontainer not found. Create it with the create-project skill (workspace .container/template)."
}

function nlm-login {
    param(
        [Parameter(Position=0)]
        [string]$Directory = '.'
    )
    $targetDir = (Get-Item $Directory).FullName
    $scriptPath = Join-Path $targetDir '.devcontainer\scripts\nlm-login.ps1'
    if (-not (Test-Path $scriptPath)) {
        Write-Error "$scriptPath が見つかりません。"
        return
    }
    & $scriptPath
}

function gws-login {
    param(
        [Parameter(Position=0)]
        [string]$Directory = '.',
        [switch]$Force
    )

    $targetDir = (Get-Item $Directory).FullName

    if (-not (Test-Path (Join-Path $targetDir '.devcontainer') -PathType Container)) {
        Write-Error "$targetDir に .devcontainer が見つかりません。"
        return
    }

    $compose   = Join-Path $targetDir '.devcontainer\docker-compose.yml'
    $container = (Get-Item $targetDir).Name

    $status = docker inspect --format '{{.State.Status}}' $container 2>$null
    if ($status -ne 'running') {
        Write-Host "Starting container..." -ForegroundColor Cyan
        docker compose -f $compose up -d
        if ($LASTEXITCODE -ne 0) { Write-Error 'Failed to start container'; return }

        $ready = $false
        for ($i = 0; $i -lt 30; $i++) {
            $status = docker inspect --format '{{.State.Status}}' $container 2>$null
            if ($status -eq 'running') { $ready = $true; break }
            Start-Sleep -Seconds 2
        }
        if (-not $ready) {
            Write-Error "$container did not start"
            docker compose -f $compose logs node
            return
        }
    } else {
        Write-Host "Container already running ($container)" -ForegroundColor Green
    }

    $scriptPath = Join-Path $targetDir '.devcontainer\scripts\gws-login.ps1'
    if (-not (Test-Path $scriptPath)) {
        Write-Error "$scriptPath が見つかりません。"
        return
    }
    & $scriptPath -ContainerName $container -Force:$Force
}

function Get-CpuPower {
    param(
        [Parameter(Mandatory=$false)]
        [ValidateSet('AC','DC','Both')]
        [string]$Power = 'Both'
    )

    # Auto-detect the GUID and Name of the active power scheme
    $activeScheme = powercfg /getactivescheme
    $guid = if ($activeScheme -match '([0-9a-fA-F]{8}-(?:[0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12})') { $Matches[1] } else { '' }
    $schemeName = if ($activeScheme -match '\((.*)\)') { $Matches[1] } else { '' }

    Write-Host "`n=== Active Power Scheme: $guid ($schemeName) ===" -ForegroundColor Cyan

    $targets = @('PROCTHROTTLEMAX', 'PERFBOOSTMODE', 'PROCTHROTTLEMIN')
    $results = [System.Collections.Generic.List[PSObject]]::new()

    foreach ($target in $targets) {
        $query = powercfg /q $guid SUB_PROCESSOR $target 2>$null
        if (-not $query) { continue }
        $queryStr = $query -join "`n"

        $acHex = if ($queryStr -match '(?:AC|AC 電源設定|Current AC Power Setting).*?: 0x([0-9a-fA-F]+)') { $Matches[1] } else { $null }
        $dcHex = if ($queryStr -match '(?:DC|DC 電源設定|Current DC Power Setting).*?: 0x([0-9a-fA-F]+)') { $Matches[1] } else { $null }

        if ($acHex -or $dcHex) {
            $acVal = if ($acHex) { [Convert]::ToInt32($acHex, 16) } else { 'N/A' }
            $dcVal = if ($dcHex) { [Convert]::ToInt32($dcHex, 16) } else { 'N/A' }

            if ($target -like '*THROTTLE*') {
                $acDisp = if ($acVal -ne 'N/A') { "$acVal%" } else { 'N/A' }
                $dcDisp = if ($dcVal -ne 'N/A') { "$dcVal%" } else { 'N/A' }
            } elseif ($target -eq 'PERFBOOSTMODE') {
                $boostMap = @{0='0 (Disabled)'; 1='1 (Enabled)'; 2='2 (Aggressive)'}
                $acDisp = if ($boostMap.ContainsKey($acVal)) { $boostMap[$acVal] } else { "$acVal" }
                $dcDisp = if ($boostMap.ContainsKey($dcVal)) { $boostMap[$dcVal] } else { "$dcVal" }
            } else {
                $acDisp = "$acVal"
                $dcDisp = "$dcVal"
            }

            $obj = [PSCustomObject]@{ Setting = $target }
            if ($Power -eq 'AC' -or $Power -eq 'Both') { $obj | Add-Member -MemberType NoteProperty -Name 'AC (Power)' -Value $acDisp }
            if ($Power -eq 'DC' -or $Power -eq 'Both') { $obj | Add-Member -MemberType NoteProperty -Name 'DC (Battery)' -Value $dcDisp }

            $results.Add($obj)
        }
    }

    if ($results.Count -gt 0) {
        $results | Format-Table -AutoSize
    } else {
        Write-Host "Processor power settings not found." -ForegroundColor Yellow
    }
}

function Set-CpuPower {
    param(
        [Parameter(Mandatory=$true)]
        [ValidateRange(0,100)]
        [int]$ThrottleMax,

        [Parameter(Mandatory=$false)]
        [ValidateSet(0,1,2)]  # 0=Disabled, 1=Enabled, 2=Aggressive
        [int]$BoostMode = 0,

        [Parameter(Mandatory=$false)]
        [ValidateSet('AC','DC','Both')]
        [string]$Power = 'DC'  # DC = on battery
    )

    # Auto-detect the GUID of the active power scheme
    $activeScheme = powercfg /getactivescheme
    $guid = if ($activeScheme -match '([0-9a-fA-F]{8}-(?:[0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12})') { $Matches[1] } else { '' }

    if ($Power -eq 'DC' -or $Power -eq 'Both') {
        powercfg /setdcvalueindex $guid SUB_PROCESSOR PROCTHROTTLEMAX $ThrottleMax
        powercfg /setdcvalueindex $guid SUB_PROCESSOR PERFBOOSTMODE $BoostMode
    }
    if ($Power -eq 'AC' -or $Power -eq 'Both') {
        powercfg /setacvalueindex $guid SUB_PROCESSOR PROCTHROTTLEMAX $ThrottleMax
        powercfg /setacvalueindex $guid SUB_PROCESSOR PERFBOOSTMODE $BoostMode
    }

    powercfg /setactive $guid
    Write-Host "Applied: GUID=$guid / ThrottleMax=$ThrottleMax% / BoostMode=$BoostMode / Target=$Power"
}

function Enable-TailnetPort {
    param(
        [ValidateRange(1,65535)]
        [int]$Port = 22,

        [ValidateSet('TCP','UDP')]
        [string]$Protocol = 'TCP'
    )

    $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if (-not $isAdmin) {
        Write-Error "Administrator privileges required. Please reopen PowerShell as Administrator."
        return
    }

    # Auto-detect the tailnet range from this machine's current Tailscale IP
    $tailscaleIp = (tailscale ip -4 2>$null | Select-Object -First 1)
    if (-not $tailscaleIp) {
        Write-Error "Could not retrieve Tailscale IP. Please check that Tailscale is running."
        return
    }

    $octets = $tailscaleIp.Trim() -split '\.'
    $maskedSecondOctet = [int]$octets[1] -band 0xC0
    $tailnetCidr = "{0}.{1}.0.0/10" -f $octets[0], $maskedSecondOctet

    try {
        New-NetFirewallRule -DisplayName "Allow $Protocol $Port (Tailnet only)" -Direction Inbound -Protocol $Protocol -LocalPort $Port -RemoteAddress $tailnetCidr -Action Allow -ErrorAction Stop | Out-Null
    } catch {
        Write-Error "Failed to create firewall rule: $($_.Exception.Message)"
        return
    }

    Write-Host "Firewall rule created: $Protocol $Port allowed from $tailnetCidr (detected via $tailscaleIp)" -ForegroundColor Green
}

function Get-TailnetPorts {
    $rules = Get-NetFirewallRule -DisplayName "Allow * (Tailnet only)" -ErrorAction SilentlyContinue
    if (-not $rules) {
        Write-Host "No tailnet-only firewall rules found." -ForegroundColor DarkGray
        return
    }

    $rules | ForEach-Object {
        $portFilter = $_ | Get-NetFirewallPortFilter
        $addressFilter = $_ | Get-NetFirewallAddressFilter
        [PSCustomObject]@{
            DisplayName   = $_.DisplayName
            Protocol      = $portFilter.Protocol
            LocalPort     = $portFilter.LocalPort
            RemoteAddress = $addressFilter.RemoteAddress -join ','
            Direction     = $_.Direction
            Enabled       = $_.Enabled
        }
    } | Format-Table -AutoSize
}

function Get-ServerMode {
    <#
    .SYNOPSIS
        Show the current state of the 24/7 server settings applied by Set-ServerMode.ps1.
    .DESCRIPTION
        Checks power plan, sleep, lid action, Windows Update, sshd and Tailscale
        against their expected values and prints a checklist. Read-only (no changes).
    #>
    [CmdletBinding()]
    param()

    function Write-Check([string]$Label, [bool]$Ok, [string]$Detail) {
        $mark  = if ($Ok) { '[OK]' } else { '[--]' }
        $color = if ($Ok) { 'Green' } else { 'Yellow' }
        Write-Host ('  {0,-4} {1,-34} {2}' -f $mark, $Label, $Detail) -ForegroundColor $color
    }

    function Get-PowerIndex([string]$SubGroup, [string]$Setting) {
        # powercfg output is localized, so key on the AC/DC token plus the
        # trailing hex value instead of the English "Power Setting Index" label.
        $out = powercfg /query SCHEME_CURRENT $SubGroup $Setting 2>$null
        $r = [pscustomobject]@{ AC = $null; DC = $null }
        foreach ($line in $out) {
            if ($line -match '(0x[0-9a-fA-F]+)\s*$') {
                $val = [Convert]::ToInt64($Matches[1], 16)
                if ($line -match '(?i)(^|\s)AC(\s|$)')     { $r.AC = $val }
                elseif ($line -match '(?i)(^|\s)DC(\s|$)') { $r.DC = $val }
            }
        }
        return $r
    }

    Write-Host ''
    Write-Host '=== Server mode settings status ===' -ForegroundColor Cyan

    # Power plan
    $active     = ((powercfg /getactivescheme) -join ' ').Trim()
    $activeGuid = if ($active -match '([0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12})') { $Matches[1] } else { $active }
    Write-Check 'High performance power plan' ($activeGuid -eq '8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c') $activeGuid

    # Sleep (STANDBYIDLE)
    $sleep = Get-PowerIndex 'SUB_SLEEP' 'STANDBYIDLE'
    Write-Check 'Sleep disabled (AC/DC)' (($sleep.AC -eq 0) -and ($sleep.DC -eq 0)) "AC=$($sleep.AC) DC=$($sleep.DC) (0=disabled)"

    # Hibernation feature
    $hibOff = -not (Test-Path (Join-Path $env:SystemRoot 'hiberfil.sys'))
    Write-Check 'Hibernation feature OFF' $hibOff $(if ($hibOff) { 'no hiberfil.sys' } else { 'hiberfil.sys present' })

    # Lid close action (LIDACTION)
    $lid = Get-PowerIndex 'SUB_BUTTONS' '5ca83367-6e45-459f-a27b-476b1d01c936'
    Write-Check 'Lid close -> do nothing (AC/DC)' (($lid.AC -eq 0) -and ($lid.DC -eq 0)) "AC=$($lid.AC) DC=$($lid.DC) (0=do nothing)"

    # Windows Update policy
    $auPath = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU'
    $noAuto = (Get-ItemProperty -Path $auPath -Name 'NoAutoUpdate' -ErrorAction SilentlyContinue).NoAutoUpdate
    Write-Check 'WU auto-update policy disabled' ($noAuto -eq 1) "NoAutoUpdate=$noAuto"

    foreach ($svcName in 'wuauserv', 'UsoSvc') {
        $s = Get-Service -Name $svcName -ErrorAction SilentlyContinue
        if ($s) {
            Write-Check "$svcName disabled" ($s.StartType -eq 'Disabled') "StartType=$($s.StartType) Status=$($s.Status)"
        } else {
            Write-Check "$svcName disabled" $false 'not found'
        }
    }

    # sshd
    $sshd = Get-Service -Name 'sshd' -ErrorAction SilentlyContinue
    if ($sshd) {
        Write-Check 'sshd automatic & running' (($sshd.StartType -eq 'Automatic') -and ($sshd.Status -eq 'Running')) "StartType=$($sshd.StartType) Status=$($sshd.Status)"
    } else {
        Write-Check 'sshd' $false 'not installed'
    }

    # Tailscale
    $ts = Get-Service -Name 'Tailscale' -ErrorAction SilentlyContinue
    if ($ts) {
        Write-Check 'Tailscale automatic' ($ts.StartType -eq 'Automatic') "StartType=$($ts.StartType) Status=$($ts.Status)"
    } else {
        Write-Check 'Tailscale' $false 'service not found'
    }

    Write-Host ''
}
Set-Alias -Name servermode -Value Get-ServerMode
'@

$part2Clinic = @'
function Load-SecretEnvironment {
    if (Get-Module -ListAvailable Microsoft.PowerShell.SecretStore) {
        Get-SecretInfo -Vault LocalStore -ErrorAction SilentlyContinue | ForEach-Object {
            $name = $_.Name
            $val = Get-Secret -Name $name -AsPlainText -ErrorAction SilentlyContinue
            if ($val) { Set-Content -Path "Env:\$name" -Value $val }
        }
    }
}

Load-SecretEnvironment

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

function Clear-DesktopTaskbar {
    param([switch]$DryRun)
    $scriptPath = "$HOME\workspace\My_init_setting\windows\settings\Clear-DesktopTaskbar.ps1"
    if (Test-Path $scriptPath) {
        & $scriptPath @PSBoundParameters
    } else {
        Write-Host "Error: Could not find $scriptPath" -ForegroundColor Red
    }
}
'@

if ($ProfileType -eq 'Clinic') {
    $part1 = $part1Clinic
    $part2 = $part2Clinic
}

$managedSection = "$markerStart`n$part1`n$part2`n$markerEnd"

# The profile was reset in step 1, so write the managed section to the clean file
$newContent = "$managedSection`n"

# Write file with UTF-8 BOM. Without BOM, Windows PowerShell 5.1 reads the profile
# using the system ANSI code page (e.g. Shift-JIS in Japanese locale),
# which misinterprets UTF-8 bytes in comments/messages and causes parse errors.
$utf8Bom = New-Object System.Text.UTF8Encoding $true
[System.IO.File]::WriteAllText($profilePath, $newContent, $utf8Bom)

Set-SecretStoreConfiguration -Authentication None -Interaction None -Confirm:$false

Write-Host "PowerShell profile written from scratch." -ForegroundColor Green
Write-Host "Please restart PowerShell to apply the changes." -ForegroundColor Yellow
