<#
.SYNOPSIS
    private PC の SSH 公開鍵を生成し、remote 機の administrators_authorized_keys に登録する
.DESCRIPTION
    1. 指定された秘密鍵（既定 ~/.ssh/id_ed25519）が無ければ ssh-keygen でパスフレーズなしの Ed25519 鍵を生成する
       （Set-OrcaClient.ps1 の自動同期タスクが無人で接続できるようにするため）。
    2. ssh <HostUser>@<HostName>（初回のみパスワード入力）で remote 機へ接続し、
       C:\ProgramData\ssh\administrators_authorized_keys（標準ユーザーなら ~/.ssh/authorized_keys）へ
       重複なく公開鍵を UTF-8（BOM なし）で追記し、Windows OpenSSH 必須の icacls 権限を設定する。
    3. BatchMode=yes でパスワードなしログインが通ることを即座に検証する。
.EXAMPLE
    .\Register-RemoteSshKey.ps1 -HostName wsb3-remote -HostUser lesen
#>

param(
    [Parameter(Mandatory = $true)][string]$HostName,
    [string]$HostUser = $env:USERNAME,
    [string]$IdentityFile = '~/.ssh/id_ed25519',
    [switch]$DryRun
)

Set-ExecutionPolicy Bypass -Scope Process -Force
$ErrorActionPreference = 'Stop'

function Resolve-HomePath([string]$Path) {
    if ($Path -eq '~') { return $HOME }
    if ($Path -match '^~[/\\](.*)$') { return (Join-Path $HOME $Matches[1]) }
    return $Path
}

function Resolve-TailscaleIp([string]$Target) {
    $t = $Target.Trim()
    if ($t -match '^\d{1,3}(\.\d{1,3}){3}$') { return $t }
    $tsCmd = Get-Command tailscale -ErrorAction SilentlyContinue
    $tsExe = if ($tsCmd) { $tsCmd.Source } else { Join-Path $env:ProgramFiles 'Tailscale\tailscale.exe' }
    if (-not (Test-Path -LiteralPath $tsExe)) {
        if ($DryRun) { Write-Warning "tailscale.exe が見つからないため '$t' の IP 解決をスキップします。"; return $t }
        throw "tailscale.exe が見つかりません。Tailscale を導入するか 100.x.y.z の IP を直接指定してください。"
    }
    $resolved = (& $tsExe ip -4 $t 2>$null | Select-Object -First 1)
    if ($LASTEXITCODE -ne 0 -or -not $resolved -or $resolved.Trim() -notmatch '^\d{1,3}(\.\d{1,3}){3}$') {
        if ($DryRun) { Write-Warning "'$t' の Tailscale IPv4 を解決できませんでした（DryRun 続行）。"; return $t }
        throw "'$t' の Tailscale IPv4 を解決できませんでした。Tailscale 接続状態を確認するか 100.x.y.z の IP を直接指定してください。"
    }
    return $resolved.Trim()
}

$resolvedIp = Resolve-TailscaleIp $HostName
if ($resolvedIp -ne $HostName.Trim()) {
    Write-Host "Tailscale IP 解決: $HostName -> $resolvedIp" -ForegroundColor Cyan
}
$HostName = $resolvedIp

$keyPath = Resolve-HomePath $IdentityFile
$pubPath = "$keyPath.pub"
$sshDir  = Split-Path -Parent $keyPath

foreach ($cmd in 'ssh', 'ssh-keygen') {
    if (-not (Get-Command $cmd -ErrorAction SilentlyContinue)) {
        Write-Error "$cmd が見つかりません。Windows の OpenSSH クライアントを有効化してください。"
        return
    }
}

# 1. Generate Ed25519 key pair locally if missing
if (-not (Test-Path -LiteralPath $keyPath) -or -not (Test-Path -LiteralPath $pubPath)) {
    $comment = "$env:USERNAME@$env:COMPUTERNAME"
    if ($DryRun) {
        Write-Host "[DRY RUN] ssh-keygen -t ed25519 -f `"$keyPath`" -C `"$comment`" -N `"`"" -ForegroundColor Yellow
    } else {
        if ($sshDir -and -not (Test-Path -LiteralPath $sshDir)) {
            New-Item -ItemType Directory -Force -Path $sshDir | Out-Null
        }
        Write-Host "SSH 鍵ペアを生成します: $keyPath" -ForegroundColor Cyan
        # Pass empty passphrase via raw argument string (PS 5.1 strips bare "" in array args).
        $p = Start-Process -FilePath 'ssh-keygen.exe' -ArgumentList "-t ed25519 -f `"$keyPath`" -C `"$comment`" -N `"`"`"" -NoNewWindow -Wait -PassThru
        if ($p.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $pubPath)) {
            Write-Error "ssh-keygen に失敗しました（終了コード $($p.ExitCode)）。"
            return
        }
        Write-Host "公開鍵を生成しました: $pubPath" -ForegroundColor Green
    }
} else {
    Write-Host "既存の SSH 鍵を使用します: $pubPath" -ForegroundColor DarkGray
}

$pubKey = if ($DryRun -and -not (Test-Path -LiteralPath $pubPath)) {
    'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDRYRUNEXAMPLE dummy@dryrun'
} else {
    (Get-Content -LiteralPath $pubPath -Raw -Encoding UTF8).Trim()
}

if ($pubKey -notmatch '^(ssh-|ecdsa-|sk-)') {
    Write-Error "公開鍵の形式が不正です: $pubPath"
    return
}

# 2. Build the remote PowerShell snippet (UTF-8 no BOM + strict Windows OpenSSH ACLs).
#    Executed via powershell.exe -EncodedCommand so it works identically whether the remote
#    sshd default shell is cmd.exe or powershell.exe.
$pubB64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($pubKey))
$remoteScript = @"
`$ErrorActionPreference = 'Stop'
`$pub = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('$pubB64')).Trim()
`$principal = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
`$isAdmin = `$principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
`$ak = if (`$isAdmin) { 'C:\ProgramData\ssh\administrators_authorized_keys' } else { Join-Path `$env:USERPROFILE '.ssh\authorized_keys' }
`$dir = Split-Path -Parent `$ak
if (-not (Test-Path -LiteralPath `$dir)) { New-Item -ItemType Directory -Force -Path `$dir | Out-Null }
`$lines = @()
if (Test-Path -LiteralPath `$ak) {
    `$lines = @(Get-Content -LiteralPath `$ak -Encoding UTF8 | Where-Object { `$_.Trim() -ne '' })
}
if (`$lines -contains `$pub) {
    Write-Output "ALREADY_REGISTERED: `$ak"
} else {
    `$lines += `$pub
    `$utf8NoBom = New-Object System.Text.UTF8Encoding `$false
    [System.IO.File]::WriteAllText(`$ak, ((`$lines -join "``n") + "``n"), `$utf8NoBom)
    Write-Output "REGISTERED: `$ak"
}
if (`$isAdmin) {
    & icacls.exe `$ak /inheritance:r /grant '*S-1-5-18:F' '*S-1-5-32-544:F' | Out-Null
} else {
    & icacls.exe `$ak /inheritance:r /grant '*S-1-5-18:F' '*S-1-5-32-544:F' "`$(`$env:USERDOMAIN)\`$(`$env:USERNAME):F" | Out-Null
}
if (`$LASTEXITCODE -ne 0) { throw "icacls failed with `$LASTEXITCODE" }
Write-Output "ACL_OK: `$ak"
"@
$encodedRemote = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($remoteScript))
$target = "$HostUser@$HostName"

if ($DryRun) {
    Write-Host "[DRY RUN] ssh $target powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand <...>" -ForegroundColor Yellow
    Write-Host "[DRY RUN] Verify passwordless login: ssh -i `"$keyPath`" -o BatchMode=yes -o ConnectTimeout=10 $target `"echo SSH_KEY_OK`"" -ForegroundColor Yellow
    return
}

Write-Host ""
Write-Host "リモート機 ($target) へ公開鍵を登録します。" -ForegroundColor Cyan
Write-Host "初回のみフィンガープリント確認（yes）とリモート側 Windows パスワードの入力が必要です。" -ForegroundColor Yellow
& ssh.exe $target "powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand $encodedRemote"
if ($LASTEXITCODE -ne 0) {
    Write-Error "リモート機への公開鍵登録に失敗しました（ssh 終了コード $LASTEXITCODE）。Tailscale 接続と sshd 起動を確認してください。"
    return
}

# 3. Verify key-based (passwordless) authentication immediately
Write-Host ""
Write-Host "パスワードなし SSH 接続を確認しています..." -ForegroundColor Cyan
$verify = & ssh.exe -i $keyPath -o BatchMode=yes -o ConnectTimeout=10 $target "echo SSH_KEY_OK" 2>&1
if ($LASTEXITCODE -eq 0 -and ("$verify" -match 'SSH_KEY_OK')) {
    Write-Host "完了: $target への公開鍵認証が確認できました。" -ForegroundColor Green
    Write-Host "続けて Setup.cmd の「リモートSSH設定（private）」を実行できます。" -ForegroundColor Green
} else {
    Write-Warning "公開鍵の追記は完了しましたが、自動接続確認に失敗しました: $verify"
    Write-Warning "秘密鍵にパスフレーズがある場合は ssh-agent に登録してください。"
}
