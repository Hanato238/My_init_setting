# windows/updater/ — 自動更新スクリプト

各PCが GitHub 上の構成（このリポジトリ）を定期的に確かめ、変わっていれば自分で適用する（プル型）ための PowerShell スクリプト。
タスクスケジューラから起動する。設定・更新のどの処理にも LLM（AI）は使わない（PowerShell・Windows 標準機能・winget / choco のみ）。
全体設計は [../FLEET.md](../FLEET.md)。

| ファイル | 役割 |
|---------|------|
| `Invoke-MachineUpdate.ps1` | マシン段。SYSTEM で起動の5分後と6時間ごと。全ロール |
| `Invoke-UserUpdate.ps1` | ユーザー段。ログオン時に本人の権限で。private / remote のみ（lending では何もしない） |
| `Register-Updater.ps1` | 2つのタスクの登録（冪等）と `-Unregister`。`-RunNow` で両方の段を今すぐ流す（新しい PC の初回セットアップの入口） |
| `../ui/Show-SetupWindow.ps1` | セットアップの画面。リポジトリ直下の `Setup.cmd` から開く。状態の表示と、上の各スクリプトを呼ぶボタンだけ |
| `UpdaterCore.psm1` | 判断ロジック（適用要否・未登録判定・レポート・送信先・outbox の再送・ログ・ロック）。Windows に依存しない |
| `../fleet-server/` | 管理サーバー（レポートの受信・保存とダッシュボードの配信）。`Register-FleetServer.ps1` を server.json の host のマシン段が呼ぶ |
| `../tests/` | `UpdaterCore.psm1` / `Set-Aliases.ps1` などの Pester テスト（画面の状態表示 `Get-SetupStatus` も含む） |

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
   - `Set-WindowsSettings.ps1 -Part Machine`（Windows の機能の有効化）
   - remote なら `Set-ServerMode.ps1 -Mode On`（sshd が無ければ Windows の追加機能として入れる）
5. 自分が `fleet/server.json` の host なら、`windows/fleet-server/Register-FleetServer.ps1` を実行して管理サーバー（タスク・ダッシュボード）を最新にする（適用の有無に関係なく毎回。失敗はレポートの failures に載せるだけで止めない）
6. レポート（`fleet/dashboard/sample/reports.json` の1件と同じ形）を作って管理サーバーへ送る。送り先は `config.json` の `reportUrl`、無ければ `https://<server.json の host 小文字>.<MagicDNS 接尾辞>/api/report`（接尾辞は `tailscale status --json` の `MagicDNSSuffix`）。Tailscale のノード名が Windows のホスト名と同じであることが前提（改名・重複で `-1` が付くと届かない。そのときは `reportUrl` で固定する）。
   送る前に `outbox\` の未送信分を古い順に再送し、成功したものは消す（途中で失敗したらそこで止める）。送り先が決まらないか送れなければ、新しいレポートも `outbox\` に溜めて次回に回す

**ユーザー段**（`Invoke-UserUpdate.ps1`）: マシン段が最後に適用したコミットを使い、
`Install-Apps.ps1 -Scope User -Update`（`wingetUser` の winget アプリを `--scope user` で、npm / uv / cargo、PowerShell モジュール。Node 22 が無ければ入れる）、
`Set-Aliases.ps1`（本人の `$PROFILE` だけを書くので全ユーザーに流す）、`Set-McpServers.ps1` を流す。
そのユーザーの初回（`user-state.json` が無いとき）だけ、`Set-WindowsSettings.ps1 -Part User`（デスクトップとタスクバーの整理、Docker の WSL 連携）と
`Set-Workspace.ps1` も流す。タスクバーのピン留めを毎回消さないよう、2回目以降は流さない。
適用コミットが変わったか前回から24時間以上経ったときだけ動く。失敗した段があれば、次のログオンでもう一度すべて流す。

## 新しい PC の初回セットアップ

Start-Setup.ps1 は使わず、自動更新スクリプトの登録から始める。登録したその場で、日々の更新と同じ経路（マシン段 → ユーザー段）で全部入る。

前提: OOBE で作った管理者ユーザーでサインイン済み。ホスト名が `fleet/hosts.json` に登録され、GitHub の main に push 済み。
Git でこのリポジトリを clone 済み（無ければ main の zip を展開したものでよい）。

### 画面から（おすすめ）

リポジトリ直下の **`Setup.cmd` をダブルクリック**する。UAC で「はい」を押すと、セットアップの画面（`Show-SetupWindow.ps1`）が開く。

上に状態（台帳のロール・適用済みのコミット・自動更新のタスク）が出るので、上から順にボタンを押す。

| ボタン | 中身 | いつ |
|-------|-----|-----|
| 最新にする | `git pull --ff-only`（手元に変更があれば行わない） | 最初に |
| 1. 確認（何も変えない） | `Invoke-MachineUpdate.ps1 -DryRun` | 次に。結果の行が緑なら進む |
| 2. セットアップ／今すぐ更新 | `Register-Updater.ps1 -RunNow`（実行中はマシン段のログも流れる） | 初回は1時間ほど。終わったら再起動 |
| 3. WSL（再起動の後） | `Setup-Wsl.ps1` を別の窓で | 再起動の後。Ubuntu のユーザー名とパスワードはその窓で入力 |
| bws 秘密情報同期 | `Initialize-Security.ps1` を別の窓で | remote の Tailscale 参加前、または API キー同期時（lending は不要） |
| 4. Tailscale にログイン | private はブラウザ（`tailscale up`）、remote / lending は Auth Key（`TAILSCALE_AUTHKEY_REMOTE` / `TAILSCALE_AUTHKEY_LENDING`：環境変数 → `LocalStore` → 画面入力）で `--unattended` 参加 | アプリ導入後（remote は bws 同期後） |
| リモートSSH鍵登録（private） | `windows\tools\Register-RemoteSshKey.ps1` を別窓で（`~/.ssh/id_ed25519` 自動生成 → `remote` 機の `administrators_authorized_keys` 追記＋`icacls`＋接続確認） | private PC から remote 機へ初めて SSH 接続する前（下の「リモートSSH設定」の直前） |
| リモートSSH設定（private） | `windows\tools\Set-OrcaClient.ps1`（Tailnet IP `100.x.y.z` で `Host remote` を設定〔既存 `winhost` も移行〕し、`ProxyJump remote` の `orca-containers.conf` 自動同期タスクを登録。winhost 経由の古いコンテナ設定は削除。Orca の既存 SSH ターゲットは更新されないので Orca で削除・再追加） | private PC から remote 機の devcontainer へ接続したいとき（Tailscale・公開鍵登録後に 1 回） |
| デスクトップ整理・workspace | `Start-Setup.ps1 -WindowsSettings -Workspace`（ショートカット全削除・黒単色壁紙・BGInfo 適用＆自動起動・workspace 作成） | ユーザー段の初回が流れなかった PC、または壁紙・BGInfo を再適用したいとき |
| アプリ再確認 | `winget` / `choco` / `npm` / `uv` / `cargo` の導入状況を再取得 | 左欄のアプリ一覧を更新したいとき |
| 既存を消して入れ直す | `Remove-OldSetup.ps1 -SetupFiles -Uninstall ...` → 続けて「2」と同じ `Register-Updater.ps1 -RunNow` | 以前の版・別の版のセットアップや、台帳と違う方法で入れたアプリがある PC をやり直したいとき |
| 台帳にないアプリ | 台帳にないアプリを一覧し、チェックしたものだけ `Remove-OldSetup.ps1 -Uninstall ...` | 台帳の外のアプリを整理したいとき（自動では消さない） |
| ログのフォルダを開く | `C:\ProgramData\PCManagement\logs` | 失敗したとき |

- 画面下部には「セットアップ・ログ」タブ（左欄に全対象アプリの導入状況 `済`/`未`・バージョン、右欄に実行ログ）と「ボタンの説明・手順」タブがあり、各ボタンへのマウスオーバーでも 1 行説明が表示される。
- 台帳に未登録なら、状態の1行目が赤くなり、「2」は押せない。
- マシン段が動いている間（タスクでも手で始めたものでも）は「マシン段が実行中」と出て、「最新にする」と「2」は押せない。
- 終わると、終了コードとログの `failures=N` から、緑（完了）か赤（失敗）の一行が出る。赤なら、ログの `FAILED` の行を見る。
- 画面を閉じても、始めた処理は裏で続く。
- 「デスクトップ整理・workspace」は、以前に自動更新を動かしたことがあって `%LOCALAPPDATA%\PCManagement\user-state.json` が残っている PC 向け。そういう PC では、ユーザー段の初回だけの処理が流れないため。

### 既にある別のものを消して入れ直す

以前の版・別の版のセットアップが残っている PC や、台帳のアプリを手動・Store・choco など別の方法で入れてある PC は、
「既存を消して入れ直す」を押す。確認ダイアログに消すものが出るので、見てから「消して入れ直す」（または「確認だけ（DryRun）」）を押す。

- 消す: `\PCManagement\` のタスク（直後に登録し直す。`FleetServer` は server.json の host でない PC だけ）、
  `C:\ProgramData\PCManagement\` の `bin\` の今の版にないファイル・`repo\` の適用中でないスナップショット・`tmp\`・`winget-export.json`、
  旧来の Start-Setup.ps1 の `%LOCALAPPDATA%\MyInitSetting\`（`install-profile.txt`・`installed-manifest.json`）と `%TEMP%\My_init_setting\`
- 残す: `logs\`・`outbox\`・`server\`・`config.json`・`state.json`、`%LOCALAPPDATA%\PCManagement\`（ユーザー段のログと状態）
- アプリ: 台帳のアプリが `fleet/packages/equivalents.json` に並べた別の入れ方（別のマネージャー・別の winget ID・Store）で
  ID の完全一致で見つかったら一覧に出る（最初からチェック済み。外せる）。チェックしたものをアンインストールしてから「2」を流し、台帳の方法で入れ直す。
  見つからないアプリを足すときは equivalents.json にグループを足す。
- 「台帳にないアプリ」は別のボタン。`winget` / `choco` / `npm -g` / `uv tool` / `cargo` にあって台帳にないものが出る（チェックなし）。
  チェックしたものだけ消す。ランタイム（VC++・.NET 等）・Edge・Store アプリ・パッケージマネージャー本体・Office・WSL は出さない。

コマンドでは（管理者の PowerShell）:

```powershell
.\windows\updater\Remove-OldSetup.ps1 -SetupFiles -DryRun                 # 以前の版の残りで消すものを見る
.\windows\updater\Remove-OldSetup.ps1 -SetupFiles                         # 消す（このあと Register-Updater.ps1 -RunNow）
.\windows\updater\Remove-OldSetup.ps1 -Uninstall 'choco|googlechrome'     # 指定したアプリを消す（manager|id）
```

### コマンドで

管理者の **Windows PowerShell 5.1** で:

```powershell
cd <このリポジトリ>
git pull
Set-ExecutionPolicy Bypass -Scope Process -Force

# 1. 何も変えずに、role / ring と導入対象を確かめる
.\windows\updater\Invoke-MachineUpdate.ps1 -DryRun

# 2. 登録 → マシン段（SYSTEM、全アプリを入れるので初回は1時間ほどかかる）→ ユーザー段（この人）
.\windows\updater\Register-Updater.ps1 -RunNow
```

待っている間の進み具合は、別の PowerShell で
`Get-Content "C:\ProgramData\PCManagement\logs\update-$(Get-Date -Format yyyyMMdd).log" -Tail 20 -Wait`。

段に入っていないもの（手で1回だけ）:

| 作業 | コマンド | 段に入れていない理由 |
|-----|---------|------------------|
| 再起動 | — | WSL と Windows の機能の有効化に要る。自動では再起動しない |
| WSL の Ubuntu | `.\windows\tools\Setup-Wsl.ps1`（再起動の後） | Ubuntu の初回起動でユーザー名とパスワードを対話で決めるため |
| Tailscale | `tailscale up` | ブラウザでのログインが要るため |
| API キー | `.\windows\Start-Setup.ps1 -SyncSecrets -IncludeLocalApps` | bws のトークンを毎回手で渡す設計のため（FLEET.md） |

2人目以降のユーザーは、初めてサインインしたときにユーザー段のタスクが同じことをする。

## 置き場所

| パス | 中身 |
|-----|------|
| `C:\ProgramData\PCManagement\state.json` | 前回適用した SHA・日時・role / ring / tags |
| `C:\ProgramData\PCManagement\repo\<sha>\` | 適用したコミット（今回と前回の2つを残す） |
| `C:\ProgramData\PCManagement\bin\` | タスクが起動するスクリプトのコピー（適用のたびに更新） |
| `C:\ProgramData\PCManagement\logs\update-YYYYMMDD.log` | マシン段のログ（30日で削除） |
| `C:\ProgramData\PCManagement\outbox\` | 未送信のレポート（次回のマシン段が古い順に再送して消す） |
| `C:\ProgramData\PCManagement\config.json` | 任意。`{ "reportUrl": "https://..." }` を書くと送り先をそれに固定する。無ければ server.json の host の tailnet URL |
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
.\updater\Register-Updater.ps1 -RunNow   # 登録して、マシン段を1回動かして待ち、続けてユーザー段を流す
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

`Register-Updater.ps1 -RunNow`（または `Start-Setup.ps1 -Update`。登録済みなら中でこれを呼ぶ）でも同じことができる。
マシン段のタスクを SHA に関係なく今すぐ動かし（`force-next-run` を置く）、終わるのを待ってユーザー段を本人の権限で流す。

### 5. ユーザー段

サインアウトしてサインインし直し、1分ほど待つ。

```powershell
Get-Content "$env:LOCALAPPDATA\PCManagement\logs\user-update-$(Get-Date -Format yyyyMMdd).log" -Tail 40
```

npm / uv の更新、Set-Aliases、MCP 設定が流れていること（そのユーザーの初回なら windows-settings と workspace も）。

### 6. 解除

```powershell
.\updater\Register-Updater.ps1 -Unregister
# 状態・ログ・outbox も消すなら
Remove-Item C:\ProgramData\PCManagement -Recurse -Force
```

## テスト（Linux / Windows どちらでも）

```powershell
Invoke-Pester -Path windows/tests   # Pester 5
```
