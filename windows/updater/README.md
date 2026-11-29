# windows/updater/ — 自動更新スクリプト

各PCが GitHub 上の構成（このリポジトリ）を定期的に確かめ、変わっていれば自分で適用する（プル型）ための PowerShell スクリプト。
タスクスケジューラから起動する。設定・更新のどの処理にも LLM（AI）は使わない（PowerShell・Windows 標準機能・winget / choco のみ）。
全体設計は [../FLEET.md](../FLEET.md)。

| ファイル | 役割 |
|---------|------|
| `Invoke-MachineUpdate.ps1` | マシン段。SYSTEM で起動の5分後と6時間ごと。全ロール |
| `Invoke-UserUpdate.ps1` | ユーザー段。ログオン時に本人の権限で。private / remote のみ（lending では何もしない） |
| `Register-Updater.ps1` | 2つのタスクの登録（冪等）と `-Unregister` |
| `UpdaterCore.psm1` | 判断ロジック（適用要否・未登録判定・レポート・outbox・ログ・ロック）。Windows に依存しない |
| `tests/` | `UpdaterCore.psm1` の Pester テスト |

## 動き

**マシン段**（`Invoke-MachineUpdate.ps1`）

1. `fleet/hosts.json`（GitHub の main）から自分のホスト名の role / ring / tags を読む。未登録なら何も適用せず、レポートだけ作る
2. ring のブランチ（main / release）の最新 SHA を GitHub API で取る
3. 次のどれかなら適用する。どれでもなければレポートだけ
   - SHA が前回適用したものと違う
   - hosts.json の role / ring / tags が前回と違う
   - 前回の全適用から24時間以上経った（ドリフト補正）
4. 適用: `archive/<sha>.zip` を `repo\<sha>\` に展開し、そこから
   - `Install-Apps.ps1 -Role <role> -Tags <tags> -Scope Machine -Update -IncludeLocalApps`（winget / choco / local）
   - remote なら `Set-ServerMode.ps1 -Mode On`
5. レポート（`fleet/dashboard/sample/reports.json` の1件と同じ形）を作る。送信先が未設定か送れなければ `outbox\` に溜める（送信はフェーズ3）

**ユーザー段**（`Invoke-UserUpdate.ps1`）: マシン段が最後に適用したコミットを使い、
`Install-Apps.ps1 -Scope User -Update`（npm / uv / cargo、PowerShell モジュール）、`Set-Aliases.ps1`、`Set-McpServers.ps1` を流す。
適用コミットが変わったか前回から24時間以上経ったときだけ動く。`Set-Aliases.ps1` は管理者として動いているときだけ流す
（標準ユーザーだと UAC を求めてしまうため飛ばす。必要なら `Start-Setup.ps1 -Aliases` を手で）。

## 置き場所

| パス | 中身 |
|-----|------|
| `C:\ProgramData\PCManagement\state.json` | 前回適用した SHA・日時・role / ring / tags |
| `C:\ProgramData\PCManagement\repo\<sha>\` | 適用したコミット（今回と前回の2つを残す） |
| `C:\ProgramData\PCManagement\bin\` | タスクが起動するスクリプトのコピー（適用のたびに更新） |
| `C:\ProgramData\PCManagement\logs\update-YYYYMMDD.log` | マシン段のログ（30日で削除） |
| `C:\ProgramData\PCManagement\outbox\` | 未送信のレポート |
| `C:\ProgramData\PCManagement\config.json` | `{ "reportUrl": "" }`（フェーズ3で送信先を書く。無ければ outbox に溜める） |
| `%LOCALAPPDATA%\PCManagement\logs\user-update-YYYYMMDD.log` | ユーザー段のログ（30日で削除） |
| `%LOCALAPPDATA%\PCManagement\user-state.json` | ユーザー段の前回実行 |

`C:\ProgramData\PCManagement\` は SYSTEM と Administrators だけが書ける（Users は読み取りのみ）。
標準ユーザーが置いたファイルを SYSTEM が実行しないようにするため。

## 検証用PC（private、ring = main）での実機確認

管理者の **Windows PowerShell 5.1**（`powershell.exe`）で行う。

### 1. 登録前の確認

```powershell
cd <このリポジトリ>\windows
# ホスト名が fleet/hosts.json に main で登録されていること（例: PRV-01）
$env:COMPUTERNAME
# 何も変えずに、何が起きるかを見る（GitHub は読む。zip は取らずこのコピーで -DryRun 実行）
.\updater\Invoke-MachineUpdate.ps1 -DryRun
```

### 2. 登録

```powershell
Set-ExecutionPolicy Bypass -Scope Process -Force
.\updater\Register-Updater.ps1 -DryRun   # 行う内容の確認
.\updater\Register-Updater.ps1 -RunNow   # 登録して、マシン段をすぐ1回動かす
Get-ScheduledTask -TaskPath '\PCManagement\' | Format-Table TaskName, State
(Get-ScheduledTask -TaskPath '\PCManagement\' -TaskName MachineUpdate).Principal   # UserId が SYSTEM
```

確かめること:
- `MachineUpdate` のトリガーが「起動時（5分遅延）」と「6時間ごと」、`UserUpdate` が「ログオン時（全ユーザー）」になっている（`taskschd.msc` の `PCManagement` フォルダ）
- `C:\ProgramData\PCManagement\` の権限が SYSTEM・Administrators フル、Users 読み取りだけ（`icacls C:\ProgramData\PCManagement`）

### 3. 手動トリガーとログ

```powershell
Start-ScheduledTask -TaskPath '\PCManagement\' -TaskName MachineUpdate
Get-ScheduledTaskInfo -TaskPath '\PCManagement\' -TaskName MachineUpdate   # LastRunTime / LastTaskResult (0)
Get-Content "C:\ProgramData\PCManagement\logs\update-$(Get-Date -Format yyyyMMdd).log" -Tail 40 -Wait
Get-Content C:\ProgramData\PCManagement\state.json
Get-ChildItem C:\ProgramData\PCManagement\outbox | Sort-Object LastWriteTime | Select-Object -Last 1 | Get-Content
```

確かめること:
- ログが出て、`Decision: apply=True (first-run)` → `Applied <sha>` となる
- 2回目をすぐ動かすと `Decision: apply=False (up-to-date)` になり、レポートだけ outbox に増える
- レポートの `appliedSha` が state.json と同じで、`packages.winget` / `packages.choco` に入っているアプリが並ぶ（SYSTEM から winget が見えている）

### 4. main に push したあと

1. このリポジトリの main に何か1コミット push する（例: `fleet/packages/private.json` に1件足す）
2. 手動トリガー（上の `Start-ScheduledTask`）を実行する。待つなら最長6時間
3. ログが `Decision: apply=True (sha-changed)` になり、`state.json` の `appliedSha` が push したコミットの SHA に変わる
4. `C:\ProgramData\PCManagement\repo\` に新旧2つのコミットだけが残っている

`Start-Setup.ps1 -Update` でも同じことができる。登録済みなら、マシン段のタスクを SHA に関係なく今すぐ動かし
（`force-next-run` を置く）、終わるのを待ってユーザー段を本人の権限で流す。

### 5. ユーザー段

サインアウトしてサインインし直し、1分ほど待つ。

```powershell
Get-Content "$env:LOCALAPPDATA\PCManagement\logs\user-update-$(Get-Date -Format yyyyMMdd).log" -Tail 40
```

npm / uv の更新と MCP 設定が流れていること（管理者ユーザーなら Set-Aliases も）。

### 6. 解除

```powershell
.\updater\Register-Updater.ps1 -Unregister
# 状態・ログ・outbox も消すなら
Remove-Item C:\ProgramData\PCManagement -Recurse -Force
```

## テスト（Linux / Windows どちらでも）

```powershell
Invoke-Pester -Path windows/updater/tests   # Pester 5
```
