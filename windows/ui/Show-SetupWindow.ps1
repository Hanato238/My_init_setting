<#
.SYNOPSIS
    セットアップの画面。リポジトリ直下の Setup.cmd をダブルクリックすると開く
.DESCRIPTION
    状態（台帳・適用済みコミット・自動更新のタスク）を表示し、ボタンから既存のスクリプトを呼ぶ。
    画面は入口と表示だけで、処理はすべて既存のスクリプト（Register-Updater.ps1 など）が行う。
      最新にする                 git pull --ff-only（手元に変更があれば行わない）
      1. 確認                    Invoke-MachineUpdate.ps1 -DryRun
      2. セットアップ／今すぐ更新  Register-Updater.ps1 -RunNow（マシン段のログも流す）
      既存を消して入れ直す       Remove-OldSetup.ps1 -SetupFiles（以前の版の残り）と、台帳のアプリの別の入れ方のアンインストール、
                                 そのあと 2. と同じ Register-Updater.ps1 -RunNow（台帳の方法で入れ直す）。対象は確認ダイアログで見せる
      台帳にないアプリ           winget / choco / npm -g / uv tool / cargo にあって台帳にないものを一覧し、チェックしたものだけ消す
      3. WSL                     Setup-Wsl.ps1（別の窓。Ubuntu のユーザー作成が対話のため）
      4. Tailscale               tailscale up（別の窓。ブラウザが開く）
      デスクトップ整理・workspace  Start-Setup.ps1 -WindowsSettings -Workspace
    子プロセスの出力は一時ファイルに書かせ、1秒ごとのタイマーで画面に足す
    （Windows PowerShell 5.1 で別スレッドのイベントを扱わずに済むようにするため）。
    PowerShell と Windows 標準（WinForms・タスクスケジューラ）だけで動く。LLM（AI）は使わない。
.PARAMETER NoElevate
    管理者に昇格せずに開く（画面の確認用。状態の表示と「1. 確認」は動くが、「2. セットアップ」は失敗する）
#>

param([switch]$NoElevate)

Set-ExecutionPolicy Bypass -Scope Process -Force

# --- Elevation: register tasks / run the machine stage need an administrator. ---
$principal = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
if (-not $NoElevate -and -not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    try {
        Start-Process powershell.exe -Verb RunAs -WindowStyle Hidden `
            -ArgumentList "-NoProfile -STA -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$PSCommandPath`""
    } catch {
        # UAC was declined.
    }
    return
}

Add-Type -AssemblyName System.Windows.Forms, System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

function Show-Fatal([string]$Message) {
    [void][System.Windows.Forms.MessageBox]::Show($Message, 'PC セットアップ', 'OK', 'Error')
}

try {
    Import-Module (Join-Path $PSScriptRoot '..\updater\UpdaterCore.psm1') -Force
} catch {
    Show-Fatal "UpdaterCore.psm1 を読み込めません: $_"
    return
}

$repoRoot  = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$dataRoot  = Join-Path $env:ProgramData 'PCManagement'
$logDir    = Join-Path $dataRoot 'logs'
$hostName  = $env:COMPUTERNAME
$psExe     = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$workDir   = Join-Path $env:TEMP 'PCManagementSetup'
New-Item -ItemType Directory -Force -Path $workDir | Out-Null

# --- Reading the current state ---

function Get-LocalHead {
    $git = Get-Command git -ErrorAction SilentlyContinue
    if (-not $git) { return '' }
    $out = & $git.Source -C $repoRoot rev-parse HEAD 2>$null
    if ($LASTEXITCODE -ne 0) { return '' }
    return ([string]$out).Trim()
}

# update.lock is held (FileShare.None) while a machine stage runs, by the task or by hand.
# Opening it for a moment fails exactly then. The window never holds it.
function Test-MachineStageLocked {
    $path = Join-Path $dataRoot 'update.lock'
    if (-not (Test-Path -LiteralPath $path)) { return $false }
    try {
        $fs = [System.IO.File]::Open($path, 'Open', 'Read', 'ReadWrite')
        $fs.Dispose()
        return $false
    } catch [System.IO.IOException] {
        return $true
    } catch {
        return $false
    }
}

function Get-MachineTask {
    $t = Get-ScheduledTask -TaskPath '\PCManagement\' -TaskName 'MachineUpdate' -ErrorAction SilentlyContinue
    if (-not $t) { return $null }
    $info = Get-ScheduledTaskInfo -TaskPath '\PCManagement\' -TaskName 'MachineUpdate' -ErrorAction SilentlyContinue
    return @{ State = [string]$t.State; LastRunTime = $info.LastRunTime; LastTaskResult = $info.LastTaskResult }
}

$script:hostEntry = $null
$script:remoteHosts = @()
function Get-CurrentStatus {
    $hosts = $null; $hostsError = ''
    $hostsPath = Join-Path $repoRoot 'fleet\hosts.json'
    try {
        $hosts = Get-Content -LiteralPath $hostsPath -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json
    } catch {
        $hostsError = $_.Exception.Message
    }
    $script:hostEntry = $null
    $script:remoteHosts = @()
    if ($hosts) {
        try { $script:hostEntry = Get-HostEntry -Hosts $hosts -HostName $hostName } catch { }
        foreach ($p in $hosts.PSObject.Properties) {
            if ($p.Value -and $p.Value.role -eq 'remote') { $script:remoteHosts += $p.Name.ToLowerInvariant() }
        }
    }
    return Get-SetupStatus -HostName $hostName -Hosts $hosts -HostsError $hostsError `
        -State (Read-UpdaterState (Join-Path $dataRoot 'state.json')) -Task (Get-MachineTask) `
        -Locked (Test-MachineStageLocked) -LocalHead (Get-LocalHead)
}

# --- Window ---

$uiFont   = New-Object System.Drawing.Font('Yu Gothic UI', 10)
$logFont  = New-Object System.Drawing.Font('Consolas', 9)
$colors   = @{
    ok    = [System.Drawing.Color]::FromArgb(0, 110, 40)
    info  = [System.Drawing.Color]::FromArgb(40, 40, 40)
    warn  = [System.Drawing.Color]::FromArgb(160, 90, 0)
    error = [System.Drawing.Color]::FromArgb(180, 0, 0)
}

$form = New-Object System.Windows.Forms.Form
$form.Text = "PC セットアップ — $hostName"
$form.Size = New-Object System.Drawing.Size(1140, 740)
$form.MinimumSize = New-Object System.Drawing.Size(840, 520)
$form.StartPosition = 'CenterScreen'
$form.Font = $uiFont

$statusBox = New-Object System.Windows.Forms.RichTextBox
$statusBox.Dock = 'Top'
$statusBox.Height = 130
$statusBox.ReadOnly = $true
$statusBox.BorderStyle = 'None'
$statusBox.BackColor = [System.Drawing.SystemColors]::Control
$statusBox.Font = $uiFont

$buttonPanel = New-Object System.Windows.Forms.FlowLayoutPanel
$buttonPanel.Dock = 'Top'
$buttonPanel.AutoSize = $true
$buttonPanel.Padding = New-Object System.Windows.Forms.Padding(6)

$resultLabel = New-Object System.Windows.Forms.Label
$resultLabel.Dock = 'Top'
$resultLabel.Height = 28
$resultLabel.TextAlign = 'MiddleLeft'
$resultLabel.Padding = New-Object System.Windows.Forms.Padding(8, 0, 0, 0)
$resultLabel.Font = New-Object System.Drawing.Font('Yu Gothic UI', 10, [System.Drawing.FontStyle]::Bold)

$toolTip = New-Object System.Windows.Forms.ToolTip
$toolTip.AutoPopDelay = 10000
$toolTip.InitialDelay = 400

$tabs = New-Object System.Windows.Forms.TabControl
$tabs.Dock = 'Fill'

$mainTab = New-Object System.Windows.Forms.TabPage('セットアップ・ログ')
$helpTab = New-Object System.Windows.Forms.TabPage('ボタンの説明・手順')

$split = New-Object System.Windows.Forms.SplitContainer
$split.Dock = 'Fill'
$split.Size = New-Object System.Drawing.Size(1100, 500)
$split.Panel1MinSize = 280
$split.Panel2MinSize = 300
$split.SplitterDistance = 480

$appHeader = New-Object System.Windows.Forms.Label
$appHeader.Dock = 'Top'
$appHeader.Height = 26
$appHeader.TextAlign = 'MiddleLeft'
$appHeader.Padding = New-Object System.Windows.Forms.Padding(6, 0, 0, 0)
$appHeader.Font = New-Object System.Drawing.Font('Yu Gothic UI', 9.5, [System.Drawing.FontStyle]::Bold)
$appHeader.Text = 'アプリ導入状況: 確認中…'
$appHeader.ForeColor = $colors.info

$appList = New-Object System.Windows.Forms.ListView
$appList.Dock = 'Fill'
$appList.View = 'Details'
$appList.FullRowSelect = $true
$appList.GridLines = $true
$appList.HeaderStyle = 'Nonclickable'
$appList.Font = New-Object System.Drawing.Font('Yu Gothic UI', 9)
[void]$appList.Columns.Add('状態', 44)
[void]$appList.Columns.Add('種別', 82)
[void]$appList.Columns.Add('アプリ / パッケージ', 225)
[void]$appList.Columns.Add('バージョン / 備考', 110)

$split.Panel1.Controls.Add($appList)
$split.Panel1.Controls.Add($appHeader)

$logBox = New-Object System.Windows.Forms.RichTextBox
$logBox.Dock = 'Fill'
$logBox.ReadOnly = $true
$logBox.Font = $logFont
$logBox.BackColor = [System.Drawing.Color]::White
$logBox.WordWrap = $false
$split.Panel2.Controls.Add($logBox)
$mainTab.Controls.Add($split)

$helpBox = New-Object System.Windows.Forms.RichTextBox
$helpBox.Dock = 'Fill'
$helpBox.ReadOnly = $true
$helpBox.BorderStyle = 'None'
$helpBox.BackColor = [System.Drawing.Color]::White
$helpBox.Font = New-Object System.Drawing.Font('Yu Gothic UI', 9.5)
$helpBox.WordWrap = $true
$helpTab.Controls.Add($helpBox)

[void]$tabs.TabPages.Add($mainTab)
[void]$tabs.TabPages.Add($helpTab)

# Docking runs in reverse order of adding: the last Top control ends up highest.
$form.Controls.Add($tabs)
$form.Controls.Add($resultLabel)
$form.Controls.Add($buttonPanel)
$form.Controls.Add($statusBox)

function Add-Log([string]$Text, [string]$Level = 'info') {
    if (-not $Text) { return }
    $logBox.SelectionStart = $logBox.TextLength
    $logBox.SelectionLength = 0
    $logBox.SelectionColor = $colors[$Level]
    $logBox.AppendText($Text)
    if (-not $Text.EndsWith("`n")) { $logBox.AppendText("`r`n") }
    $logBox.SelectionStart = $logBox.TextLength
    $logBox.ScrollToCaret()
}

function Set-Result([string]$Text, [string]$Level) {
    $resultLabel.Text = $Text
    $resultLabel.ForeColor = $colors[$Level]
}

# --- Running a step as a child process ---
# $script:job = @{ Name; Process; Files = @(@{ Path; Pos }); Text (StringBuilder) }
$script:job = $null
$script:invJob = $null
$script:status = $null
# Last app inventory (@{ Expected; Installed }), used by the two "replace" buttons.
$script:inventory = $null
# Run by Complete-Step after the current step: { param($Code, $Failures) }. Chains the reinstall
# after the removal (Remove-OldSetup.ps1 -> Register-Updater.ps1 -RunNow).
$script:afterStep = $null

# Returns the complete lines appended to the file since the last call (UTF-8). A line
# still being written stays for the next call, so a character is never split.
function Read-NewLines($File) {
    if (-not (Test-Path -LiteralPath $File.Path)) { return '' }
    try {
        $fs = [System.IO.File]::Open($File.Path, 'Open', 'Read', 'ReadWrite')
    } catch { return '' }
    try {
        if ($fs.Length -lt $File.Pos) { $File.Pos = 0 }   # rotated / recreated
        $count = $fs.Length - $File.Pos
        if ($count -le 0) { return '' }
        [void]$fs.Seek($File.Pos, 'Begin')
        $buf = New-Object byte[] $count
        $read = $fs.Read($buf, 0, $count)
        $last = [Array]::LastIndexOf($buf, [byte]10, $read - 1)
        if ($last -lt 0) { return '' }
        $File.Pos += $last + 1
        $text = [System.Text.Encoding]::UTF8.GetString($buf, 0, $last + 1)
        return $text.TrimStart([char]0xFEFF)
    } finally {
        $fs.Dispose()
    }
}

function Start-Step {
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$Exe,
        [Parameter(Mandatory)][string]$Arguments,
        [string[]]$TailFiles = @()
    )
    if ($script:job) { return }
    $tabs.SelectedTab = $mainTab
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $out = Join-Path $workDir "$stamp-out.txt"
    $err = Join-Path $workDir "$stamp-err.txt"
    Add-Log ''
    Add-Log "===== $Name を開始 ($(Get-Date -Format 'HH:mm:ss')) =====" 'info'
    Set-Result "実行中: $Name …" 'info'
    try {
        $p = Start-Process -FilePath $Exe -ArgumentList $Arguments -WorkingDirectory $repoRoot -WindowStyle Hidden `
            -RedirectStandardOutput $out -RedirectStandardError $err -PassThru
        $null = $p.Handle   # keeps ExitCode readable after the process ends
    } catch {
        Add-Log "起動できませんでした: $_" 'error'
        Set-Result "$Name を起動できませんでした" 'error'
        return
    }
    $files = @(@{ Path = $out; Pos = 0 }, @{ Path = $err; Pos = 0 })
    foreach ($t in $TailFiles) {
        # Start at the current end: only what this run writes.
        $pos = 0
        if (Test-Path -LiteralPath $t) { $pos = (Get-Item -LiteralPath $t).Length }
        $files += @{ Path = $t; Pos = $pos }
    }
    $script:job = @{ Name = $Name; Process = $p; Files = $files; Text = New-Object System.Text.StringBuilder }
    Update-Buttons
}

# A PowerShell script in a child powershell.exe with every stream as UTF-8 stdout.
function Start-ScriptStep([string]$Name, [string]$ScriptPath, [hashtable]$Params = @{}, [string[]]$TailFiles = @()) {
    $command = '[Console]::OutputEncoding = [Text.Encoding]::UTF8; $ProgressPreference = ''SilentlyContinue''; ' +
        (ConvertTo-ScriptCommand -ScriptPath $ScriptPath -Params $Params) + ' *>&1 | ForEach-Object { "$_" }'
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
    Start-Step -Name $Name -Exe $psExe -Arguments "-NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand $encoded" -TailFiles $TailFiles
}

function Receive-StepOutput {
    foreach ($f in $script:job.Files) {
        $text = Read-NewLines $f
        if ($text) {
            [void]$script:job.Text.Append($text)
            Add-Log $text.TrimEnd("`r", "`n")
        }
    }
}

function Complete-Step {
    Receive-StepOutput
    $p = $script:job.Process
    $code = $p.ExitCode
    $text = $script:job.Text.ToString()
    $failures = 0
    foreach ($m in [regex]::Matches($text, 'failures=(\d+)')) { $failures = [Math]::Max($failures, [int]$m.Groups[1].Value) }
    $name = $script:job.Name
    foreach ($f in $script:job.Files | Select-Object -First 2) { Remove-Item -LiteralPath $f.Path -Force -ErrorAction SilentlyContinue }
    $script:job = $null
    $next = $script:afterStep
    $script:afterStep = $null

    if ($code -eq 0 -and $failures -eq 0) {
        Set-Result "完了: $name（$(Get-Date -Format 'HH:mm')）" 'ok'
        Add-Log "===== $name 完了 =====" 'ok'
    } elseif ($code -eq 0) {
        Set-Result "完了しましたが、失敗した項目が $failures 件あります: $name。ログの FAILED の行を確認してください" 'error'
        Add-Log "===== $name 完了（failures=$failures） =====" 'error'
    } else {
        Set-Result "失敗: $name（終了コード $code）。ログを確認してください" 'error'
        Add-Log "===== $name 失敗（終了コード $code） =====" 'error'
    }
    if ($next) {
        & $next $code $failures
        # A chained step is running: the inventory is read again when it ends.
        if ($script:job) { Update-Status; return }
    }
    Update-Status
    Start-AppInventory
}

# --- App installation status check (child process, polled by the 1s timer) ---

function Start-AppInventory {
    if ($script:invJob) { return }
    if (-not $script:hostEntry) {
        $appHeader.Text = 'アプリ導入状況: ホスト未登録のため確認できません'
        $appHeader.ForeColor = $colors.warn
        $appList.Items.Clear()
        return
    }
    $outFile = Join-Path $workDir 'inventory.json'
    Remove-Item -LiteralPath $outFile -Force -ErrorAction SilentlyContinue
    $corePath = (Join-Path $PSScriptRoot '..\updater\UpdaterCore.psm1') -replace "'", "''"
    $outEsc   = $outFile -replace "'", "''"
    $cmd = @"
[Console]::OutputEncoding = [Text.Encoding]::UTF8
`$ProgressPreference = 'SilentlyContinue'
Import-Module '$corePath' -Force
`$mPath = [Environment]::GetEnvironmentVariable('PATH', 'Machine')
`$uPath = [Environment]::GetEnvironmentVariable('PATH', 'User')
`$env:PATH = "`$mPath;`$uPath"
foreach (`$extra in @((Join-Path `$env:LOCALAPPDATA 'Author Software\nvm\shims'), (Join-Path `$env:LOCALAPPDATA 'Author Software\nvm'), (Join-Path `$env:USERPROFILE '.cargo\bin'), (Join-Path `$env:USERPROFILE '.local\bin'))) {
    if ((Test-Path `$extra) -and (`$env:PATH -notlike "*`$extra*")) { `$env:PATH = "`$extra;`$env:PATH" }
}
`$tools = [ordered]@{ winget = `$false; choco = `$false; npm = `$false; uv = `$false; cargo = `$false }
`$winget = @(); `$choco = @(); `$npm = @(); `$uv = @(); `$cargo = @()

`$wgCmd = Get-Command winget -ErrorAction SilentlyContinue
`$wgExe = if (`$wgCmd) { `$wgCmd.Source } else {
    (Get-ChildItem -Path "`$env:ProgramFiles\WindowsApps\Microsoft.DesktopAppInstaller_*__8wekyb3d8bbwe\winget.exe" -ErrorAction SilentlyContinue | Sort-Object FullName | Select-Object -Last 1).FullName
}
if (`$wgExe) {
    `$tools.winget = `$true
    `$wgTmp = Join-Path `$env:TEMP "setup-winget-export-`$PID.json"
    try {
        & `$wgExe export -o `$wgTmp --include-versions --accept-source-agreements 2>`$null | Out-Null
        if (Test-Path -LiteralPath `$wgTmp) { `$winget = ConvertFrom-WingetExport (Get-Content -LiteralPath `$wgTmp -Raw -Encoding UTF8) -IncludeSource }
    } catch { } finally { Remove-Item -LiteralPath `$wgTmp -Force -ErrorAction SilentlyContinue }
}
if (Get-Command choco -ErrorAction SilentlyContinue) {
    `$tools.choco = `$true
    try {
        `$major = 0; `$ver = (choco --version 2>`$null) | Select-Object -First 1
        if ("`$ver" -match '^(\d+)\.') { `$major = [int]`$Matches[1] }
        `$lines = if (`$major -ge 2) { choco list -r 2>`$null } else { choco list --local-only -r 2>`$null }
        `$choco = ConvertFrom-ChocoList @(`$lines)
    } catch { }
}
if (Get-Command npm -ErrorAction SilentlyContinue) {
    `$tools.npm = `$true
    try {
        `$npmOut = (npm ls -g --depth=0 --json 2>`$null) -join "``n"
        `$npm = ConvertFrom-NpmList `$npmOut
    } catch { }
}
if (Get-Command uv -ErrorAction SilentlyContinue) {
    `$tools.uv = `$true
    try { `$uv = ConvertFrom-UvToolList @(uv tool list 2>`$null) } catch { }
}
if (Get-Command cargo -ErrorAction SilentlyContinue) {
    `$tools.cargo = `$true
    try { `$cargo = ConvertFrom-CargoInstallList @(cargo install --list 2>`$null) } catch { }
}
`$payload = [ordered]@{ winget = @(`$winget); choco = @(`$choco); npm = @(`$npm); uv = @(`$uv); cargo = @(`$cargo); tools = `$tools }
Write-Utf8File -Path '$outEsc' -Text (`$payload | ConvertTo-Json -Depth 5)
"@
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($cmd))
    $appHeader.Text = 'アプリ導入状況: 確認中…'
    $appHeader.ForeColor = $colors.info
    try {
        $p = Start-Process -FilePath $psExe -ArgumentList "-NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand $encoded" `
            -WorkingDirectory $repoRoot -WindowStyle Hidden -PassThru
        $script:invJob = @{ Process = $p; OutFile = $outFile; Role = $script:hostEntry.Role; Tags = @($script:hostEntry.Tags) }
        Update-Buttons
    } catch {
        $appHeader.Text = "アプリ導入状況: 確認を開始できませんでした ($_)"
        $appHeader.ForeColor = $colors.error
    }
}

function Complete-AppInventory {
    $job = $script:invJob
    $script:invJob = $null
    try {
        if (-not (Test-Path -LiteralPath $job.OutFile)) {
            $appHeader.Text = 'アプリ導入状況: 取得できませんでした'
            $appHeader.ForeColor = $colors.error
            return
        }
        $raw = Get-Content -LiteralPath $job.OutFile -Raw -Encoding UTF8 | ConvertFrom-Json
        $expected = Get-ExpectedPackages -PackagesDir (Join-Path $repoRoot 'fleet\packages') -Role $job.Role -Tags $job.Tags
        $installed = @{
            winget = @($raw.winget)
            choco  = @($raw.choco)
            npm    = @($raw.npm)
            uv     = @($raw.uv)
            cargo  = @($raw.cargo)
        }
        $tools = @{}
        if ($raw.tools) {
            foreach ($p in $raw.tools.PSObject.Properties) { $tools[$p.Name] = [bool]$p.Value }
        }
        $res = Get-AppInstallStatus -Expected $expected -Installed $installed -ToolAvailable $tools
        $script:inventory = @{ Expected = $expected; Installed = $installed }

        # Missing items first so failures stand out immediately.
        $ordered = @($res.Items | Where-Object { -not $_.Installed }) + @($res.Items | Where-Object { $_.Installed })
        $appList.BeginUpdate()
        try {
            $appList.Items.Clear()
            foreach ($item in $ordered) {
                $statusText = if ($item.Installed) { '済' } else { '未' }
                $detail     = if ($item.Version) { $item.Version } elseif ($item.Note) { $item.Note } else { '-' }
                $lv = New-Object System.Windows.Forms.ListViewItem($statusText)
                $lv.ForeColor = if ($item.Installed) { $colors.ok } else { $colors.error }
                [void]$lv.SubItems.Add($item.Manager)
                [void]$lv.SubItems.Add($item.Id)
                [void]$lv.SubItems.Add($detail)
                [void]$appList.Items.Add($lv)
            }
        } finally {
            $appList.EndUpdate()
        }

        if ($res.Missing -eq 0) {
            $appHeader.Text = "アプリ導入状況: $($res.Installed) / $($res.Total) 済（すべて導入済み）"
            $appHeader.ForeColor = $colors.ok
        } else {
            $appHeader.Text = "アプリ導入状況: $($res.Installed) / $($res.Total) 済（未導入: $($res.Missing) 件）"
            $appHeader.ForeColor = $colors.error
        }
    } catch {
        $appHeader.Text = "アプリ導入状況: 解析エラー ($_)"
        $appHeader.ForeColor = $colors.error
    } finally {
        Remove-Item -LiteralPath $job.OutFile -Force -ErrorAction SilentlyContinue
        Update-Buttons
    }
}

# --- Tailscale auth key lookup (env -> SecretStore LocalStore -> masked input dialog) ---

function Show-AuthKeyDialog([string]$EnvName, [string]$Role, [string]$Tailnet) {
    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = 'Tailscale Auth Key の入力'
    $dlg.Size = New-Object System.Drawing.Size(520, 220)
    $dlg.FormBorderStyle = 'FixedDialog'
    $dlg.StartPosition = 'CenterParent'
    $dlg.MaximizeBox = $false
    $dlg.MinimizeBox = $false
    $dlg.Font = $uiFont

    $lbl = New-Object System.Windows.Forms.Label
    $lbl.Location = New-Object System.Drawing.Point(14, 14)
    $lbl.Size = New-Object System.Drawing.Size(476, 68)
    $lbl.Text = "環境変数および SecretStore (LocalStore) に $EnvName が見つかりませんでした。`r`n" +
                "ロール: $Role / Tailnet: $Tailnet 用の Auth Key（tskey-auth-...）を入力してください。`r`n" +
                "（bws に登録済みの場合は先に「bws 秘密情報同期」を実行してください）"

    $tb = New-Object System.Windows.Forms.TextBox
    $tb.Location = New-Object System.Drawing.Point(14, 90)
    $tb.Size = New-Object System.Drawing.Size(476, 26)
    $tb.UseSystemPasswordChar = $true

    $ok = New-Object System.Windows.Forms.Button
    $ok.Text = 'OK'
    $ok.Location = New-Object System.Drawing.Point(324, 132)
    $ok.Size = New-Object System.Drawing.Size(80, 30)
    $ok.DialogResult = [System.Windows.Forms.DialogResult]::OK

    $cancel = New-Object System.Windows.Forms.Button
    $cancel.Text = 'キャンセル'
    $cancel.Location = New-Object System.Drawing.Point(410, 132)
    $cancel.Size = New-Object System.Drawing.Size(80, 30)
    $cancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel

    $dlg.AcceptButton = $ok
    $dlg.CancelButton = $cancel
    $dlg.Controls.AddRange(@($lbl, $tb, $ok, $cancel))
    try {
        if ($dlg.ShowDialog($form) -ne [System.Windows.Forms.DialogResult]::OK) { return '' }
        return $tb.Text.Trim()
    } finally {
        $dlg.Dispose()
    }
}

function Get-TailscaleAuthKey([string]$EnvName, [string]$Role, [string]$Tailnet) {
    foreach ($scope in 'Process', 'User', 'Machine') {
        $val = [Environment]::GetEnvironmentVariable($EnvName, $scope)
        if (-not [string]::IsNullOrWhiteSpace($val)) {
            return @{ Key = $val.Trim(); Source = "環境変数 $EnvName ($scope)" }
        }
    }
    if (Get-Module -ListAvailable Microsoft.PowerShell.SecretStore) {
        try {
            Import-Module Microsoft.PowerShell.SecretManagement, Microsoft.PowerShell.SecretStore -ErrorAction SilentlyContinue
            $val = Get-Secret -Name $EnvName -Vault LocalStore -AsPlainText -ErrorAction SilentlyContinue
            if (-not [string]::IsNullOrWhiteSpace($val)) {
                return @{ Key = $val.Trim(); Source = "SecretStore (LocalStore) の $EnvName" }
            }
        } catch { }
    }
    $entered = Show-AuthKeyDialog -EnvName $EnvName -Role $Role -Tailnet $Tailnet
    if (-not [string]::IsNullOrWhiteSpace($entered)) {
        return @{ Key = $entered; Source = '画面入力' }
    }
    return $null
}

function Get-TailscalePeerIpMap {
    $map = @{}
    $tsCmd = Get-Command tailscale -ErrorAction SilentlyContinue
    $tsExe = if ($tsCmd) { $tsCmd.Source } else { Join-Path $env:ProgramFiles 'Tailscale\tailscale.exe' }
    if (-not (Test-Path -LiteralPath $tsExe)) { return $map }
    try {
        $st = & $tsExe status --json 2>$null | Out-String | ConvertFrom-Json
        if ($st.Self -and $st.Self.HostName -and $st.Self.TailscaleIPs) {
            $map[$st.Self.HostName.ToLowerInvariant()] = [string]$st.Self.TailscaleIPs[0]
        }
        if ($st.Peer) {
            foreach ($p in $st.Peer.PSObject.Properties) {
                $v = $p.Value
                if ($v -and $v.HostName -and $v.TailscaleIPs) {
                    $map[$v.HostName.ToLowerInvariant()] = [string]$v.TailscaleIPs[0]
                }
            }
        }
    } catch { }
    return $map
}

function Show-OrcaClientDialog {
    param(
        [string]$Title = 'リモート SSH 設定（private → remote コンテナ）',
        [string]$Note  = "リモート機の Tailnet IP（100.x.y.z）で ~/.ssh/config の Host remote とコンテナ自動同期（ProxyJump remote）を設定します。`r`n既存の Host winhost と winhost 経由の古いコンテナ設定は移行・削除します。`r`nOrca に登録済みの SSH ターゲットは更新されないため、Orca で削除して ~/.ssh/config から再追加してください。"
    )
    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = $Title
    $dlg.Size = New-Object System.Drawing.Size(540, 290)
    $dlg.FormBorderStyle = 'FixedDialog'
    $dlg.StartPosition = 'CenterParent'
    $dlg.MaximizeBox = $false
    $dlg.MinimizeBox = $false
    $dlg.Font = $uiFont

    $noteLbl = New-Object System.Windows.Forms.Label
    $noteLbl.Location = New-Object System.Drawing.Point(14, 12)
    $noteLbl.Size = New-Object System.Drawing.Size(496, 54)
    $noteLbl.Text = $Note

    $lblHost = New-Object System.Windows.Forms.Label
    $lblHost.Text = '接続先 Tailnet IP:'
    $lblHost.Location = New-Object System.Drawing.Point(14, 76)
    $lblHost.Size = New-Object System.Drawing.Size(175, 24)

    $tsMap = Get-TailscalePeerIpMap
    $cbHost = New-Object System.Windows.Forms.ComboBox
    $cbHost.Location = New-Object System.Drawing.Point(195, 73)
    $cbHost.Size = New-Object System.Drawing.Size(315, 26)
    $cbHost.DropDownStyle = 'DropDown'
    foreach ($rh in $script:remoteHosts) {
        $label = if ($tsMap.ContainsKey($rh)) { "$($tsMap[$rh]) ($rh)" } else { $rh }
        [void]$cbHost.Items.Add($label)
    }
    if ($cbHost.Items.Count -gt 0) { $cbHost.SelectedIndex = 0 }

    $lblUser = New-Object System.Windows.Forms.Label
    $lblUser.Text = 'リモートユーザー名 (User):'
    $lblUser.Location = New-Object System.Drawing.Point(14, 114)
    $lblUser.Size = New-Object System.Drawing.Size(175, 24)

    $tbUser = New-Object System.Windows.Forms.TextBox
    $tbUser.Location = New-Object System.Drawing.Point(195, 111)
    $tbUser.Size = New-Object System.Drawing.Size(315, 26)
    $tbUser.Text = $env:USERNAME

    $lblKey = New-Object System.Windows.Forms.Label
    $lblKey.Text = '秘密鍵 (IdentityFile):'
    $lblKey.Location = New-Object System.Drawing.Point(14, 152)
    $lblKey.Size = New-Object System.Drawing.Size(175, 24)

    $tbKey = New-Object System.Windows.Forms.TextBox
    $tbKey.Location = New-Object System.Drawing.Point(195, 149)
    $tbKey.Size = New-Object System.Drawing.Size(315, 26)
    $tbKey.Text = '~/.ssh/id_ed25519'

    $ok = New-Object System.Windows.Forms.Button
    $ok.Text = '実行'
    $ok.Location = New-Object System.Drawing.Point(344, 200)
    $ok.Size = New-Object System.Drawing.Size(80, 30)
    $ok.DialogResult = [System.Windows.Forms.DialogResult]::OK

    $cancel = New-Object System.Windows.Forms.Button
    $cancel.Text = 'キャンセル'
    $cancel.Location = New-Object System.Drawing.Point(430, 200)
    $cancel.Size = New-Object System.Drawing.Size(80, 30)
    $cancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel

    $dlg.AcceptButton = $ok
    $dlg.CancelButton = $cancel
    $dlg.Controls.AddRange(@($noteLbl, $lblHost, $cbHost, $lblUser, $tbUser, $lblKey, $tbKey, $ok, $cancel))
    try {
        if ($dlg.ShowDialog($form) -ne [System.Windows.Forms.DialogResult]::OK) { return $null }
        $h = ($cbHost.Text.Trim() -replace '\s*\(.*\)$', '').Trim()
        if (-not $h) { return $null }
        $u = $tbUser.Text.Trim()
        if (-not $u) { $u = $env:USERNAME }
        $k = $tbKey.Text.Trim()
        if (-not $k) { $k = '~/.ssh/id_ed25519' }
        return @{ HostName = $h; HostUser = $u; IdentityFile = $k }
    } finally {
        $dlg.Dispose()
    }
}

# --- Replacing what is already there (既存を消して入れ直す / 台帳にないアプリ) ---

function Get-PackageEquivalentsTable {
    $path = Join-Path $repoRoot 'fleet\packages\equivalents.json'
    if (-not (Test-Path -LiteralPath $path)) { return , @() }
    return , (ConvertFrom-PackageEquivalents (Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json))
}

# Confirmation dialog listing what will be removed. $InfoText is shown read-only (not selectable);
# $Items = @(@{ Text; Ref = 'manager|id'; Checked }) are the packages the user can tick.
# Returns $null when cancelled, otherwise @{ DryRun; Refs = @('manager|id', ...) } of the ticked ones.
function Show-PlanDialog {
    param(
        [string]$Title,
        [string]$Note,
        [string]$InfoText = '',
        [string]$ListLabel = '',
        $Items = @(),
        [string]$OkText = '実行'
    )
    $Items = @($Items)
    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = $Title
    $dlg.Size = New-Object System.Drawing.Size(860, 640)
    $dlg.MinimumSize = New-Object System.Drawing.Size(620, 440)
    $dlg.StartPosition = 'CenterParent'
    $dlg.MinimizeBox = $false
    $dlg.Font = $uiFont

    $noteLbl = New-Object System.Windows.Forms.Label
    $noteLbl.Dock = 'Top'
    $noteLbl.Height = 70
    $noteLbl.Padding = New-Object System.Windows.Forms.Padding(8, 6, 8, 0)
    $noteLbl.Text = $Note

    $list = New-Object System.Windows.Forms.CheckedListBox
    $list.Dock = 'Fill'
    $list.CheckOnClick = $true
    $list.IntegralHeight = $false
    $list.Font = New-Object System.Drawing.Font('Consolas', 9)
    foreach ($it in $Items) { [void]$list.Items.Add([string]$it.Text, [bool]$it.Checked) }

    $listLbl = New-Object System.Windows.Forms.Label
    $listLbl.Dock = 'Top'
    $listLbl.Height = 26
    $listLbl.TextAlign = 'BottomLeft'
    $listLbl.Padding = New-Object System.Windows.Forms.Padding(8, 0, 0, 2)
    $listLbl.Font = New-Object System.Drawing.Font('Yu Gothic UI', 9.5, [System.Drawing.FontStyle]::Bold)
    $listLbl.Text = if ($Items.Count) { $ListLabel } else { "$ListLabel — 対象はありません" }

    $infoBox = $null
    if ($InfoText) {
        $infoBox = New-Object System.Windows.Forms.TextBox
        $infoBox.Dock = 'Top'
        $infoBox.Height = 170
        $infoBox.Multiline = $true
        $infoBox.ReadOnly = $true
        $infoBox.ScrollBars = 'Both'
        $infoBox.WordWrap = $false
        $infoBox.Font = New-Object System.Drawing.Font('Consolas', 9)
        $infoBox.Text = $InfoText
    }

    $bottom = New-Object System.Windows.Forms.FlowLayoutPanel
    $bottom.Dock = 'Bottom'
    $bottom.Height = 48
    $bottom.FlowDirection = 'RightToLeft'
    $bottom.Padding = New-Object System.Windows.Forms.Padding(6)
    $mkButton = {
        param($Text, $Result)
        $b = New-Object System.Windows.Forms.Button
        $b.Text = $Text
        $b.AutoSize = $true
        $b.Height = 32
        if ($null -ne $Result) { $b.DialogResult = $Result }
        $bottom.Controls.Add($b)
        return $b
    }
    $cancel = & $mkButton 'キャンセル' ([System.Windows.Forms.DialogResult]::Cancel)
    [void](& $mkButton $OkText ([System.Windows.Forms.DialogResult]::OK))
    # Yes = "DryRun only": nothing is changed, the commands are shown in the log.
    [void](& $mkButton '確認だけ（DryRun）' ([System.Windows.Forms.DialogResult]::Yes))
    if ($Items.Count) {
        $none = & $mkButton '全部外す' $null
        $none.Add_Click({ for ($i = 0; $i -lt $list.Items.Count; $i++) { $list.SetItemChecked($i, $false) } }.GetNewClosure())
        $all = & $mkButton '全部チェック' $null
        $all.Add_Click({ for ($i = 0; $i -lt $list.Items.Count; $i++) { $list.SetItemChecked($i, $true) } }.GetNewClosure())
    }
    $dlg.CancelButton = $cancel

    # Docking runs in reverse order of adding: Fill first, then the Top ones from the bottom up.
    $dlg.Controls.Add($list)
    $dlg.Controls.Add($bottom)
    $dlg.Controls.Add($listLbl)
    if ($infoBox) { $dlg.Controls.Add($infoBox) }
    $dlg.Controls.Add($noteLbl)
    try {
        $r = $dlg.ShowDialog($form)
        if ($r -ne [System.Windows.Forms.DialogResult]::OK -and $r -ne [System.Windows.Forms.DialogResult]::Yes) { return $null }
        $refs = @()
        foreach ($i in $list.CheckedIndices) { $refs += [string]$Items[$i].Ref }
        return @{ DryRun = ($r -eq [System.Windows.Forms.DialogResult]::Yes); Refs = $refs }
    } finally {
        $dlg.Dispose()
    }
}

function Start-SetupRun {
    $machineLog = Join-Path $logDir ("update-{0}.log" -f (Get-Date -Format 'yyyyMMdd'))
    Start-ScriptStep 'セットアップ／今すぐ更新' (Join-Path $repoRoot 'windows\updater\Register-Updater.ps1') @{ RunNow = $true } -TailFiles @($machineLog)
}

$removeScript = Join-Path $repoRoot 'windows\updater\Remove-OldSetup.ps1'

# --- Status and buttons ---

$buttons = [ordered]@{}
$buttonDocs = New-Object System.Collections.ArrayList
function New-Button {
    param(
        [Parameter(Mandatory)][string]$Key,
        [Parameter(Mandatory)][string]$Text,
        [Parameter(Mandatory)][scriptblock]$OnClick,
        [string]$Summary = '',
        [string]$Detail = '',
        [string]$When = '',
        [int]$Width = 0
    )
    $b = New-Object System.Windows.Forms.Button
    $b.Text = $Text
    $b.AutoSize = $true
    $b.Height = 34
    $b.Margin = New-Object System.Windows.Forms.Padding(4)
    if ($Width) { $b.MinimumSize = New-Object System.Drawing.Size($Width, 34) }
    if ($Summary) { $toolTip.SetToolTip($b, $Summary) }
    $b.Add_Click($OnClick)
    $buttonPanel.Controls.Add($b)
    $buttons[$Key] = $b
    [void]$buttonDocs.Add(@{ Text = $Text; Summary = $Summary; Detail = $Detail; When = $When })
}

function Initialize-HelpTab {
    $helpBox.Clear()
    $headFont = New-Object System.Drawing.Font('Yu Gothic UI', 11, [System.Drawing.FontStyle]::Bold)
    $boldFont = New-Object System.Drawing.Font('Yu Gothic UI', 9.5, [System.Drawing.FontStyle]::Bold)
    $bodyFont = New-Object System.Drawing.Font('Yu Gothic UI', 9.5)
    $add = {
        param([string]$Text, $Font, $Color)
        $helpBox.SelectionStart = $helpBox.TextLength
        $helpBox.SelectionLength = 0
        $helpBox.SelectionFont = $Font
        $helpBox.SelectionColor = $Color
        $helpBox.AppendText($Text)
    }

    & $add "基本的な手順`r`n" $headFont $colors.info
    & $add "  最新にする → 1. 確認 → 2. セットアップ／今すぐ更新 → 再起動 → 3. WSL → (remote は bws 秘密情報同期) → 4. Tailscale にログイン`r`n`r`n" $bodyFont $colors.ok

    & $add "各ボタンの説明`r`n" $headFont $colors.info
    foreach ($d in $buttonDocs) {
        & $add "■ $($d.Text)`r`n" $boldFont $colors.info
        if ($d.When)    { & $add "  いつ: $($d.When)`r`n" $bodyFont $colors.warn }
        if ($d.Summary) { & $add "  概要: $($d.Summary)`r`n" $bodyFont $colors.info }
        if ($d.Detail)  { & $add "  詳細: $($d.Detail)`r`n" $bodyFont ([System.Drawing.Color]::FromArgb(80, 80, 80)) }
        & $add "`r`n" $bodyFont $colors.info
    }

    & $add "Tailscale ログインのロール別動作`r`n" $headFont $colors.info
    & $add "  ・private : ブラウザを開いて手動ログイン（tailscale up）`r`n" $bodyFont $colors.info
    & $add "  ・remote  : bws の TAILSCALE_AUTHKEY_REMOTE（環境変数 → LocalStore → 画面入力）で --unattended 参加`r`n" $bodyFont $colors.info
    & $add "  ・lending : TAILSCALE_AUTHKEY_LENDING（環境変数 → LocalStore → 画面入力）で --unattended 参加`r`n" $bodyFont $colors.info
    $helpBox.SelectionStart = 0
}

function Update-Buttons {
    $running  = $null -ne $script:job
    $busy     = $script:status -and $script:status.Busy
    $hostOk   = $script:status -and $script:status.Registered
    $buttons.pull.Enabled      = -not $running -and -not $busy
    $buttons.check.Enabled     = -not $running
    $buttons.setup.Enabled     = -not $running -and -not $busy -and $hostOk
    # Both need the ledger and the app inventory (the window reads it in the background).
    $invReady = ($null -eq $script:invJob) -and ($null -ne $script:inventory)
    $buttons.replace.Enabled   = -not $running -and -not $busy -and $hostOk -and $invReady
    $buttons.foreign.Enabled   = -not $running -and -not $busy -and $hostOk -and $invReady
    $buttons.wsl.Enabled       = -not $running
    $buttons.bws.Enabled       = -not $running
    $buttons.tailscale.Enabled = -not $running
    $buttons.sshKey.Enabled    = -not $running
    $buttons.ssh.Enabled       = -not $running
    $buttons.desktop.Enabled   = -not $running
    $buttons.apps.Enabled      = ($null -eq $script:invJob) -and $hostOk
}

function Update-Status {
    try {
        $script:status = Get-CurrentStatus
    } catch {
        $script:status = @{ Lines = @(@{ Text = "状態を読めません: $_"; Level = 'error' }); Registered = $false; Busy = $false }
    }
    $statusBox.Clear()
    foreach ($l in $script:status.Lines) {
        $statusBox.SelectionStart = $statusBox.TextLength
        $statusBox.SelectionColor = $colors[$l.Level]
        $statusBox.AppendText("$($l.Text)`r`n")
    }
    Update-Buttons
}

New-Button -Key 'pull' -Text '最新にする' `
    -When '最初に押す' `
    -Summary '手元のリポジトリを git pull --ff-only で最新にします' `
    -Detail '未コミットの変更がある場合は安全のため中止し、変更ファイル一覧をログへ表示します。' `
    -OnClick {
    $git = Get-Command git -ErrorAction SilentlyContinue
    if (-not $git) { Add-Log 'git が見つかりません。' 'error'; return }
    $dirty = & $git.Source -C $repoRoot status --porcelain 2>$null
    if ($dirty) {
        Add-Log "手元に変更があるので git pull は行いません。変更を確認してください:`r`n$($dirty -join "`r`n")" 'warn'
        Set-Result '手元に変更があるため、最新にしませんでした' 'warn'
        return
    }
    Start-Step -Name '最新にする（git pull）' -Exe $git.Source -Arguments "-C `"$repoRoot`" pull --ff-only"
}

New-Button -Key 'check' -Text '1. 確認（何も変えない）' `
    -When 'セットアップや更新の前に' `
    -Summary '設定やアプリを変更せず、台帳・ロール・導入予定を確認します（DryRun）' `
    -Detail 'Invoke-MachineUpdate.ps1 -DryRun を実行します。結果バーが緑なら「2. セットアップ／今すぐ更新」へ進めます。' `
    -OnClick {
    Start-ScriptStep '確認（DryRun）' (Join-Path $repoRoot 'windows\updater\Invoke-MachineUpdate.ps1') @{ DryRun = $true }
}

New-Button -Key 'setup' -Text '2. セットアップ／今すぐ更新' `
    -When '初回セットアップ、または今すぐ最新構成を反映したいとき' `
    -Summary '自動更新タスクを登録し、マシン段（SYSTEM）とユーザー段を今すぐ実行します' `
    -Detail 'Register-Updater.ps1 -RunNow を実行します。初回はアプリ一式を導入するため1時間ほどかかります。完了後に左欄のアプリ導入状況を自動更新します。' `
    -OnClick {
    $answer = [System.Windows.Forms.MessageBox]::Show(
        "自動更新を登録し、マシン段とユーザー段を今すぐ流します。`r`n初回はアプリを全部入れるので1時間ほどかかります。始めますか？",
        'PC セットアップ', 'OKCancel', 'Question')
    if ($answer -ne 'OK') { return }
    Start-SetupRun
}

New-Button -Key 'replace' -Text '既存を消して入れ直す' `
    -When '以前の版・別の版のセットアップや、台帳と違う方法で入れたアプリがある PC を、このフォルダの版でやり直したいとき' `
    -Summary '以前の版のタスク・ファイルと、台帳のアプリの別の入れ方（手動・Store・choco など）を消してから「2. セットアップ」を流します' `
    -Detail ('消す: \PCManagement\ のタスク（直後に登録し直す）、ProgramData\PCManagement の bin\ の古いファイル・repo\ の古いスナップショット・tmp\、' +
        '旧来の Start-Setup.ps1 の %LOCALAPPDATA%\MyInitSetting\ と %TEMP%\My_init_setting\。残す: logs\・outbox\・server\・config.json・state.json。' +
        'アプリは fleet/packages/equivalents.json に並べた別の入れ方が ID の完全一致で見つかったものだけが対象で、確認ダイアログでチェックを外せます。') `
    -OnClick {
    if (-not $script:inventory) { Add-Log 'アプリ導入状況の確認が終わってから押してください。' 'warn'; return }
    try {
        $setupItems = @(& $removeScript -SetupFiles -ListOnly)
        $found = Get-PackageConflicts -Expected $script:inventory.Expected -Installed $script:inventory.Installed -Equivalents (Get-PackageEquivalentsTable)
    } catch {
        Add-Log "消す対象を調べられませんでした: $_" 'error'
        return
    }
    $info = New-Object System.Collections.ArrayList
    [void]$info.Add('■ 以前の版のセットアップ（すべて消す）')
    if ($setupItems.Count -eq 0) { [void]$info.Add('  なし') }
    foreach ($it in $setupItems) {
        $what = if ($it.Kind -eq 'task') { "タスク \PCManagement\$($it.Target)" } else { $it.Target }
        [void]$info.Add("  $what　— $($it.Reason)")
    }
    [void]$info.Add('  残す: logs\・outbox\・server\・config.json・state.json、%LOCALAPPDATA%\PCManagement\')
    if (@($found.Skipped).Count) {
        [void]$info.Add('■ 触らないもの（台帳の方法でも入っていると見え、同じものの可能性があるため）')
        foreach ($k in $found.Skipped) { [void]$info.Add("  [$($k.Manager)] $($k.Id) $($k.Version)　（台帳: $($k.LedgerManager) $($k.LedgerId)）") }
    }
    $items = @($found.Conflicts | ForEach-Object {
        @{ Text = ('[{0}] {1} {2}  → 台帳: {3} {4}' -f $_.Manager, $_.Id, $_.Version, $_.LedgerManager, $_.LedgerId); Ref = "$($_.Manager)|$($_.Id)"; Checked = $true }
    })
    $res = Show-PlanDialog -Title '既存を消して入れ直す' -OkText '消して入れ直す' -InfoText ($info -join "`r`n") `
        -ListLabel '台帳と違う方法で入っているアプリ（チェックしたものをアンインストールし、台帳の方法で入れ直す）' -Items $items `
        -Note ("以前の版のセットアップの残りを消し、チェックしたアプリをアンインストールしてから「2. セットアップ／今すぐ更新」を流します。`r`n" +
               "アプリは ID の完全一致で見つけたものだけです。アンインストールは元に戻せません。")
    if (-not $res) { Add-Log '既存を消して入れ直す: キャンセルしました。' 'warn'; return }
    $params = @{ SetupFiles = $true }
    if (@($res.Refs).Count) { $params.Uninstall = @($res.Refs) }
    if ($res.DryRun) {
        $params.DryRun = $true
        Start-ScriptStep '既存を消して入れ直す（DryRun）' $removeScript $params
        return
    }
    $answer = [System.Windows.Forms.MessageBox]::Show(
        ("以前の版のセットアップ $($setupItems.Count) 件を消し、アプリ $(@($res.Refs).Count) 件をアンインストールします。元に戻せません。`r`n" +
         "続けて「2. セットアップ／今すぐ更新」を流します（初回と同じく1時間ほどかかることがあります）。始めますか？"),
        'PC セットアップ', 'YesNo', 'Warning', 'Button2')
    if ($answer -ne 'Yes') { Add-Log '既存を消して入れ直す: キャンセルしました。' 'warn'; return }
    $script:afterStep = {
        param($Code, $Failures)
        if ($Code -ne 0) { Add-Log '既存の削除が途中で止まったため、セットアップは始めません。' 'error'; return }
        if ($Failures -gt 0) {
            $a = [System.Windows.Forms.MessageBox]::Show(
                "消せなかった項目が $Failures 件あります（ログの FAILED の行）。このまま「2. セットアップ／今すぐ更新」を流しますか？",
                'PC セットアップ', 'YesNo', 'Warning', 'Button2')
            if ($a -ne 'Yes') { return }
        }
        Start-SetupRun
    }
    Start-ScriptStep '既存の削除' $removeScript $params
}

New-Button -Key 'wsl' -Text '3. WSL（再起動の後）' `
    -When '初回セットアップ後の再起動のあと' `
    -Summary '別窓で Setup-Wsl.ps1 を開き、WSL / Ubuntu の初期設定を行います' `
    -Detail 'Ubuntu の初回起動時にユーザー名とパスワードを対話入力する必要があるため、別ウィンドウで起動します。' `
    -OnClick {
    $script = Join-Path $repoRoot 'windows\tools\Setup-Wsl.ps1'
    Start-Process $psExe -ArgumentList "-NoExit -NoProfile -ExecutionPolicy Bypass -File `"$script`""
    Add-Log 'WSL のセットアップを別の窓で開きました。Ubuntu のユーザー名とパスワードはその窓で入力してください。' 'info'
}

New-Button -Key 'bws' -Text 'bws 秘密情報同期' `
    -When 'remote の Tailscale 参加前、または API キーを同期したいとき' `
    -Summary '別窓で Initialize-Security.ps1 を開き、bws から SecretStore (LocalStore) へ同期します' `
    -Detail 'Bitwarden Secrets Manager のアクセストークンを入力して API キーや TAILSCALE_AUTHKEY_REMOTE 等を LocalStore へ保存します（lending では不要）。' `
    -OnClick {
    $script = Join-Path $repoRoot 'windows\tools\Initialize-Security.ps1'
    Start-Process $psExe -ArgumentList "-NoExit -NoProfile -ExecutionPolicy Bypass -File `"$script`""
    Add-Log 'bws 秘密情報同期（Initialize-Security.ps1）を別の窓で開きました。アクセストークンはその窓で入力してください。' 'info'
}

New-Button -Key 'tailscale' -Text '4. Tailscale にログイン' `
    -When 'アプリ導入後（remote は bws 同期後）' `
    -Summary 'private はブラウザログイン、remote / lending は Auth Key で無人参加（--unattended）します' `
    -Detail 'remote は TAILSCALE_AUTHKEY_REMOTE、lending は TAILSCALE_AUTHKEY_LENDING を環境変数 → LocalStore → 画面入力の順で取得し、一時ファイル経由（--auth-key=file:...）で安全に実行後すぐ削除します。' `
    -OnClick {
    $ts = Get-Command tailscale -ErrorAction SilentlyContinue
    $exe = if ($ts) { $ts.Source } else { Join-Path $env:ProgramFiles 'Tailscale\tailscale.exe' }
    if (-not (Test-Path -LiteralPath $exe)) { Add-Log 'tailscale が見つかりません。先に「2. セットアップ」でアプリを入れてください。' 'error'; return }
    if (-not $script:hostEntry) { Add-Log 'ホストが fleet/hosts.json に未登録のためロールを判定できません。' 'error'; return }

    $role = $script:hostEntry.Role
    if ((Get-TailscaleLoginMode $role) -eq 'interactive') {
        Start-Process $psExe -ArgumentList "-NoExit -NoProfile -Command `"& '$exe' up`""
        Add-Log 'tailscale up を別の窓で開きました。ブラウザでログインしてください。' 'info'
        return
    }

    $envName = Get-TailscaleAuthKeyEnvName $role
    $tailnet = Get-TailnetName $role
    $resolved = Get-TailscaleAuthKey -EnvName $envName -Role $role -Tailnet $tailnet
    if (-not $resolved) {
        Add-Log 'Tailscale の Auth Key 入力がキャンセルされました。' 'warn'
        return
    }

    $keyFile = Join-Path $workDir 'ts-authkey.tmp'
    Write-Utf8File -Path $keyFile -Text $resolved.Key
    $tsArgs = Get-TailscaleUpArgs -Role $role -AuthKeyFile $keyFile
    $exeEsc = $exe -replace "'", "''"
    $keyEsc = $keyFile -replace "'", "''"
    $argsLiteral = ($tsArgs | ForEach-Object { "'" + ($_ -replace "'", "''") + "'" }) -join ', '
    $tsCmd = "[Console]::OutputEncoding = [Text.Encoding]::UTF8; `$a = @($argsLiteral); try { & '$exeEsc' @a 2>&1 | ForEach-Object { `"`$_`" }; exit `$LASTEXITCODE } finally { Remove-Item -LiteralPath '$keyEsc' -Force -ErrorAction SilentlyContinue }"
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($tsCmd))
    Add-Log "Tailscale へ無人参加します（role=$role, tailnet=$tailnet, 取得元=$($resolved.Source)）。" 'info'
    Start-Step -Name 'Tailscale 無人参加（--unattended）' -Exe $psExe -Arguments "-NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand $encoded"
}

New-Button -Key 'sshKey' -Text 'リモートSSH鍵登録（private）' `
    -When 'private PC から remote 機へ初めて SSH 接続する前（「リモートSSH設定」の直前に1回）' `
    -Summary 'private PC の公開鍵（~/.ssh/id_ed25519.pub）を生成し、remote 機の administrators_authorized_keys へ登録します' `
    -Detail '別窓で Register-RemoteSshKey.ps1 を起動します。鍵が無ければ自動生成し、ssh で1回パスワードログインして公開鍵追記・icacls 権限設定・パスワードなし接続確認まで一括で行います。' `
    -OnClick {
    $cfg = Show-OrcaClientDialog `
        -Title 'リモート SSH 公開鍵登録（private → remote）' `
        -Note "この PC の公開鍵（未作成なら ~/.ssh/id_ed25519 を生成）を、リモート機の administrators_authorized_keys へ登録します。`r`n別の窓が開くので、初回のみリモート側 Windows のパスワードを入力してください。"
    if (-not $cfg) { Add-Log 'リモート SSH 公開鍵登録をキャンセルしました。' 'warn'; return }
    $cmd = ConvertTo-ScriptCommand -ScriptPath (Join-Path $repoRoot 'windows\tools\Register-RemoteSshKey.ps1') -Params $cfg
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($cmd))
    Start-Process $psExe -ArgumentList "-NoExit -NoProfile -ExecutionPolicy Bypass -EncodedCommand $encoded"
    Add-Log "リモート SSH 公開鍵登録（$($cfg.HostUser)@$($cfg.HostName)）を別の窓で開きました。リモート側のパスワードを入力してください。" 'info'
}

New-Button -Key 'ssh' -Text 'リモートSSH設定（private）' `
    -When 'private PC から remote 機のコンテナへ接続したいとき（Tailscale・SSH鍵登録後に1回）' `
    -Summary 'Set-OrcaClient.ps1 で Tailnet IP の Host remote と ProxyJump remote の自動同期を設定します' `
    -Detail '~/.ssh/config に Include orca-containers.conf と Host remote（HostName は Tailnet IP 100.x.y.z に自動解決、既存 Host winhost も移行、winhost 経由の古いコンテナ設定は削除）を設定し、リモート機のコンテナ接続先（ProxyJump remote）をログオン時・6時間ごとに自動同期するタスクを登録します。Orca の既存 SSH ターゲットは自動更新されないため、Orca で削除・再追加が必要です。' `
    -OnClick {
    $cfg = Show-OrcaClientDialog
    if (-not $cfg) { Add-Log 'リモート SSH 設定をキャンセルしました。' 'warn'; return }
    Start-ScriptStep 'リモートSSH設定（Set-OrcaClient）' (Join-Path $repoRoot 'windows\tools\Set-OrcaClient.ps1') $cfg
}

New-Button -Key 'desktop' -Text 'デスクトップ整理・workspace' `
    -When 'ユーザー段の初回が流れなかった PC、または壁紙・BGInfo を再適用したいとき' `
    -Summary 'ショートカット全削除・黒単色壁紙・BGInfo セットアップ・workspace 作成を行います' `
    -Detail 'Start-Setup.ps1 -WindowsSettings -Workspace を実行します。デスクトップ／タスクバーのショートカット削除、壁紙の黒単色化、BGInfo の適用＋ログオン時自動実行登録、~/workspace 作成を行います。' `
    -OnClick {
    Start-ScriptStep 'デスクトップ整理・workspace' (Join-Path $repoRoot 'windows\Start-Setup.ps1') @{ WindowsSettings = $true; Workspace = $true }
}

New-Button -Key 'apps' -Text 'アプリ再確認' `
    -When '左欄のアプリ導入一覧を最新にしたいとき' `
    -Summary 'winget / choco / npm / uv / cargo の導入状況を再取得します' `
    -Detail '別プロセスで一覧を収集するため画面は固まりません。完了すると未導入の項目を上にまとめて表示します。' `
    -OnClick {
    $tabs.SelectedTab = $mainTab
    Start-AppInventory
}

New-Button -Key 'foreign' -Text '台帳にないアプリ' `
    -When '台帳（fleet/packages）にないアプリを整理したいとき（自動では消しません）' `
    -Summary 'winget / choco / npm -g / uv tool / cargo にあって台帳にないアプリを一覧し、チェックしたものだけアンインストールします' `
    -Detail ('Windows の「アプリと機能」全部ではなく、パッケージマネージャーが ID で把握しているものに限ります。' +
        'ランタイム（VC++・.NET 等）・Edge・Store アプリ・パッケージマネージャー本体・このセットアップが別に入れるもの（Office・WSL）は出しません。最初はどれもチェックされていません。') `
    -OnClick {
    if (-not $script:inventory) { Add-Log 'アプリ導入状況の確認が終わってから押してください。' 'warn'; return }
    try {
        $unmanaged = @(Get-UnmanagedPackages -Expected $script:inventory.Expected -Installed $script:inventory.Installed -Equivalents (Get-PackageEquivalentsTable))
    } catch {
        Add-Log "一覧を作れませんでした: $_" 'error'
        return
    }
    $items = @($unmanaged | ForEach-Object { @{ Text = ('[{0}] {1} {2}' -f $_.Manager, $_.Id, $_.Version); Ref = "$($_.Manager)|$($_.Id)"; Checked = $false } })
    $res = Show-PlanDialog -Title '台帳にないアプリ' -OkText 'チェックしたものを消す' -Items $items `
        -ListLabel "台帳にないアプリ（$($items.Count) 件。消すものにチェック）" `
        -Note ("winget / choco / npm -g / uv tool / cargo にあって台帳（fleet/packages）にないものです。チェックしたものだけをアンインストールします。`r`n" +
               "ランタイム・Edge・Store アプリ・パッケージマネージャー本体などは一覧に出しません。アンインストールは元に戻せません。")
    if (-not $res) { return }
    $refs = @($res.Refs)
    if ($refs.Count -eq 0) { Add-Log '台帳にないアプリ: チェックされたものがないので何もしません。' 'info'; return }
    if ($res.DryRun) {
        Start-ScriptStep '台帳にないアプリの削除（DryRun）' $removeScript @{ Uninstall = $refs; DryRun = $true }
        return
    }
    $answer = [System.Windows.Forms.MessageBox]::Show(
        "次の $($refs.Count) 件をアンインストールします。元に戻せません。よろしいですか？`r`n`r`n$(($refs | Select-Object -First 30) -join "`r`n")$(if ($refs.Count -gt 30) { "`r`n…" })",
        'PC セットアップ', 'YesNo', 'Warning', 'Button2')
    if ($answer -ne 'Yes') { return }
    Start-ScriptStep '台帳にないアプリの削除' $removeScript @{ Uninstall = $refs }
}

New-Button -Key 'logs' -Text 'ログのフォルダを開く' `
    -When 'エラーの詳細や過去ログを確認したいとき' `
    -Summary 'C:\ProgramData\PCManagement\logs をエクスプローラーで開きます' `
    -Detail 'マシン段の日次ログ（update-YYYYMMDD.log）が保存されています。ユーザー段のログは %LOCALAPPDATA%\PCManagement\logs にあります。' `
    -OnClick {
    if (Test-Path -LiteralPath $logDir) { Start-Process explorer.exe -ArgumentList "`"$logDir`"" }
    else { Add-Log "まだログがありません（$logDir）。" 'warn' }
}

Initialize-HelpTab

# --- Timer: child output every second, status every 30 seconds ---
$script:ticks = 0
$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 1000
$timer.Add_Tick({
    try {
        if ($script:job) {
            Receive-StepOutput
            if ($script:job.Process.HasExited) { Complete-Step }
        }
        if ($script:invJob -and $script:invJob.Process.HasExited) {
            Complete-AppInventory
        }
        $script:ticks++
        if ($script:ticks % 30 -eq 0) { Update-Status }
    } catch {
        Add-Log "画面の更新でエラー: $_" 'error'
    }
})

$form.Add_Shown({
    Update-Status
    Start-AppInventory
    Add-Log "手元のリポジトリ: $repoRoot" 'info'
    Add-Log '手順: 最新にする → 1. 確認 → 2. セットアップ → 再起動 → 3. WSL → 4. Tailscale' 'info'
    $timer.Start()
})

$form.Add_FormClosing({
    param($s, $e)
    if ($script:job) {
        $answer = [System.Windows.Forms.MessageBox]::Show(
            "「$($script:job.Name)」が実行中です。画面を閉じても処理は裏で続きます。閉じますか？",
            'PC セットアップ', 'YesNo', 'Warning')
        if ($answer -ne 'Yes') { $e.Cancel = $true; return }
    }
    $timer.Stop()
})

try {
    [void]$form.ShowDialog()
} catch {
    Show-Fatal "画面でエラーが起きました: $_"
}
