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
