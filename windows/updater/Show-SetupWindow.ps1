<#
.SYNOPSIS
    セットアップの画面。リポジトリ直下の Setup.cmd をダブルクリックすると開く
.DESCRIPTION
    状態（台帳・適用済みコミット・自動更新のタスク）を表示し、ボタンから既存のスクリプトを呼ぶ。
    画面は入口と表示だけで、処理はすべて既存のスクリプト（Register-Updater.ps1 など）が行う。
      最新にする                 git pull --ff-only（手元に変更があれば行わない）
      1. 確認                    Invoke-MachineUpdate.ps1 -DryRun
      2. セットアップ／今すぐ更新  Register-Updater.ps1 -RunNow（マシン段のログも流す）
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
    Import-Module (Join-Path $PSScriptRoot 'UpdaterCore.psm1') -Force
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

function Get-CurrentStatus {
    $hosts = $null; $hostsError = ''
    $hostsPath = Join-Path $repoRoot 'fleet\hosts.json'
    try {
        $hosts = Get-Content -LiteralPath $hostsPath -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json
    } catch {
        $hostsError = $_.Exception.Message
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
$form.Size = New-Object System.Drawing.Size(980, 720)
$form.MinimumSize = New-Object System.Drawing.Size(720, 480)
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

$logBox = New-Object System.Windows.Forms.RichTextBox
$logBox.Dock = 'Fill'
$logBox.ReadOnly = $true
$logBox.Font = $logFont
$logBox.BackColor = [System.Drawing.Color]::White
$logBox.WordWrap = $false

# Docking runs in reverse order of adding: the last Top control ends up highest.
$form.Controls.Add($logBox)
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
$script:status = $null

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
    Update-Status
}

# --- Status and buttons ---

$buttons = [ordered]@{}
function New-Button([string]$Key, [string]$Text, [scriptblock]$OnClick, [int]$Width = 0) {
    $b = New-Object System.Windows.Forms.Button
    $b.Text = $Text
    $b.AutoSize = $true
    $b.Height = 34
    $b.Margin = New-Object System.Windows.Forms.Padding(4)
    if ($Width) { $b.MinimumSize = New-Object System.Drawing.Size($Width, 34) }
    $b.Add_Click($OnClick)
    $buttonPanel.Controls.Add($b)
    $buttons[$Key] = $b
}

function Update-Buttons {
    $running  = $null -ne $script:job
    $busy     = $script:status -and $script:status.Busy
    $hostOk   = $script:status -and $script:status.Registered
    $buttons.pull.Enabled      = -not $running -and -not $busy
    $buttons.check.Enabled     = -not $running
    $buttons.setup.Enabled     = -not $running -and -not $busy -and $hostOk
    $buttons.wsl.Enabled       = -not $running
    $buttons.tailscale.Enabled = -not $running
    $buttons.desktop.Enabled   = -not $running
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

New-Button 'pull' '最新にする' {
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

New-Button 'check' '1. 確認（何も変えない）' {
    Start-ScriptStep '確認（DryRun）' (Join-Path $repoRoot 'windows\updater\Invoke-MachineUpdate.ps1') @{ DryRun = $true }
}

New-Button 'setup' '2. セットアップ／今すぐ更新' {
    $answer = [System.Windows.Forms.MessageBox]::Show(
        "自動更新を登録し、マシン段とユーザー段を今すぐ流します。`r`n初回はアプリを全部入れるので1時間ほどかかります。始めますか？",
        'PC セットアップ', 'OKCancel', 'Question')
    if ($answer -ne 'OK') { return }
    $machineLog = Join-Path $logDir ("update-{0}.log" -f (Get-Date -Format 'yyyyMMdd'))
    Start-ScriptStep 'セットアップ／今すぐ更新' (Join-Path $repoRoot 'windows\updater\Register-Updater.ps1') @{ RunNow = $true } -TailFiles @($machineLog)
}

New-Button 'wsl' '3. WSL（再起動の後）' {
    $script = Join-Path $repoRoot 'windows\installer\Setup-Wsl.ps1'
    Start-Process $psExe -ArgumentList "-NoExit -NoProfile -ExecutionPolicy Bypass -File `"$script`""
    Add-Log 'WSL のセットアップを別の窓で開きました。Ubuntu のユーザー名とパスワードはその窓で入力してください。' 'info'
}

New-Button 'tailscale' '4. Tailscale にログイン' {
    $ts = Get-Command tailscale -ErrorAction SilentlyContinue
    $exe = if ($ts) { $ts.Source } else { Join-Path $env:ProgramFiles 'Tailscale\tailscale.exe' }
    if (-not (Test-Path -LiteralPath $exe)) { Add-Log 'tailscale が見つかりません。先に「2. セットアップ」でアプリを入れてください。' 'error'; return }
    Start-Process $psExe -ArgumentList "-NoExit -NoProfile -Command `"& '$exe' up`""
    Add-Log 'tailscale up を別の窓で開きました。ブラウザでログインしてください。' 'info'
}

New-Button 'desktop' 'デスクトップ整理・workspace' {
    Start-ScriptStep 'デスクトップ整理・workspace' (Join-Path $repoRoot 'windows\Start-Setup.ps1') @{ WindowsSettings = $true; Workspace = $true }
}

New-Button 'logs' 'ログのフォルダを開く' {
    if (Test-Path -LiteralPath $logDir) { Start-Process explorer.exe -ArgumentList "`"$logDir`"" }
    else { Add-Log "まだログがありません（$logDir）。" 'warn' }
}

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
        $script:ticks++
        if ($script:ticks % 30 -eq 0) { Update-Status }
    } catch {
        Add-Log "画面の更新でエラー: $_" 'error'
    }
})

$form.Add_Shown({
    Update-Status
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
