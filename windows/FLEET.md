# 複数 Windows PC の一括セットアップ・自律更新（private / remote / lending）

## Context
貸出PCだけでなく、自分の私用兼開発PC（複数台）と常時稼働の開発サーバーも含め、
「アプリの最新化」と「OS・アプリ設定の共通化」をプル型で自動適用し、同期状況をダッシュボードで見られるようにする。
土台は既存の `windows/Start-Setup.ps1`（Default/Clinic profile、-Update、-Prune、`installer/packages/local/` の choco 自作パッケージ）。
元の運用方針（WAU + LGPO + Tailnet 配布）を、このリポジトリを正とする形に組み替える。grill-me で以下を決定済み。

## ネットワーク構成（2 Tailnet）
- **自分の Tailnet**: private / remote（自分のユーザー所有、ブラウザログイン）。管理サーバーは remote 機に同居。
- **lending Tailnet**: lending PC（別 Tailnet）。Tailnet が分かれているので、lending から自分の端末へは最初から届かない。
- lending → 管理サーバーの経路は **リンク共有（正式機能）**: remote 機を lending Tailnet の管理ユーザーへ共有する。
  - 共有先でタグ端末は使えないため、lending PC は**タグなし・管理ユーザー所有**で参加（USB 上の再利用可・事前承認の認証キー、参加後に端末ごとにキー期限を無効化）。
  - 自分の Tailnet の ACL で `autogroup:shared` → remote 機の **tcp:443 のみ**許可（SSH/RDP 等には届かない）。
  - 共有された remote 機は lending Tailnet 内で隔離され、自分から lending PC へは接続できない（プル型なので問題なし）。
- lending Tailnet の ACL: lending PC 同士の通信を遮断。遠隔サポートは**必要なときだけ private 機の Tailscale を lending Tailnet に切り替え**、ACL で管理者端末からのみ RDP を許可。
- レポート送信者の照合: 管理サーバーが接続元を `tailscale whois` で確認し、報告内のホスト名と一致しなければ破棄（共有越しの接続でも whois が引けるかはフェーズ3で確認。引けなければ hosts.json に端末ごとの Tailscale IP を持たず、ホスト名＋Tailscale ノード名の一致で代替）。

## 決定事項

### 設計方針
- 設定・更新の処理は **PowerShell・Windows 標準機能（タスクスケジューラ等）・winget / choco のみ**で行い、**LLM（AI）は使わない**。
  判断は SHA の比較と経過時間など、決まった規則だけで行う。
- 各PCで動く適用の仕組みは「**自動更新スクリプト**」と呼ぶ（AI と紛らわしい旧表記は使わない）。

### 端末と台帳
- ロールは **private**（私用兼開発）/ **remote**（常時稼働の開発サーバー、ServerMode 適用、開発ツールは private と同じ）/ **lending**（貸出）。既存 Clinic は lending ＋タグ（bartender 等）に統合。
- 台帳 `fleet/hosts.json`: ホスト名 → `role` / `ring` / `tags`（tags はパッケージ追加用で、Tailscale のタグとは無関係）。未登録ホストは適用せず報告のみ。命名規則 PRV-xx / RMT-xx / LEND-xx。
- パッケージ一覧は JSON に移行: `fleet/packages/{base,private,remote,lending}.json` ＋ `fleet/packages/tags/<tag>.json`。
  形式 `{"winget":[],"wingetUser":[],"choco":[],"local":[],"npm":[],"uv":[],"cargo":[]}`。あるべき姿 = base + role + tags。Install-Apps.ps1 とダッシュボードが同じ JSON を読む。

### 配布と段階展開
- 構成の正は **公開 GitHub リポジトリ**（My_init_setting）。各PCは GitHub API でブランチの最新 SHA を確認→変化時に zip 取得（両 Tailnet 共通、Tailnet を経由しない）。Git の手動導入は不要。秘密・IP・個人情報は置かない。
- ring は2段: 検証用PC1台（private）は `main`、それ以外は `release`。昇格は release を fast-forward、戻しは revert（アプリのダウングレードは自動では起きない。削除は -Prune）。

### 自動更新スクリプト（2段）
- **マシン段**（SYSTEM、全ロール）: 起動5分後＋6時間ごと。SHA 変化時に本適用、無変化ならレポートのみ。1日1回は無条件に本適用してドリフト補正。
  内容: winget/choco マシンスコープ導入・削除、`packages/local` 自作パッケージ、LGPO、マシン設定、WAU 許可リスト生成、レポート送信。
- **ユーザー段**（ログオン時、本人権限、private / remote のみ）: wingetUser（本人のプロファイルにしか入らない winget アプリ。Orca など）・npm/uv/cargo・エイリアス・MCP。
- lending はユーザー段なし。新規ユーザー向け設定はデフォルトユーザーレジストリ（`C:\Users\Default\NTUSER.DAT`）。
- 自動再起動しない。再起動待ちはレポートしダッシュボードに表示。WU 再起動は LGPO のアクティブ時間で制御。
- 管理サーバーに届かないとき（lending の回線不調など）は、適用は続けてレポートだけローカルに保留し、次回まとめて送る。
- 秘密情報: bws 同期は自動化しない（`-SyncSecrets` は手動のまま）。lending に秘密は置かない。
- `Start-Setup.ps1 -Update` は「今すぐ実行」として残し、中身はマシン段＋ユーザー段を呼ぶ。
- ローカルログ: `C:\ProgramData\PCManagement\logs\`。

### アプリ
- 公式アプリ: **WAU を許可リスト方式（included_apps）** で使用。リストはマシン段がロール別 JSON から生成。新規導入・削除はマシン段、日々の更新は WAU（毎日＋ログオン時）。バージョン固定は一覧から外して `--version` で導入。
- 自家製・ライセンス品: 既存 `installer/packages/local/` の choco 自作パッケージを拡張。バージョン＝nuspec、差分検知＝`choco upgrade`。
  非公開バイナリ（bartender 等）は `C:\ChocoLocalAssets` 手置きをやめ、管理サーバー URL（`https://<remote機>.<自分のtailnet>.ts.net/...`、lending からは共有経由で同じ名前で届く）から取得し、**Git 側 chocolateyInstall.ps1 に記載した sha256 と照合**。version.txt は作らない。

### OS 設定（LGPO）
- base ＋ role の層構成。`LGPO.exe /parse` で作ったテキストを Git 管理し `LGPO.exe /t` で適用。lending=厳しめ、remote=常時稼働向け、private=base のみ。
- 作成手順: 検証用PCの gpedit で設定→書き出し→テキスト化→コミット。

### 管理サーバー・ダッシュボード
- **remote 機に同居**。PowerShell `System.Net.HttpListener`（localhost:8081、SYSTEM の起動時タスク）。tailnet へは直接出さず、workspace の fileserve（`tailscale serve` 443 → 127.0.0.1:8080 の proxy.py）が `/fleet/`（ダッシュボード）と `/api/`（レポート）を中継する。
- 役割: レポート受信→`reports/<host>.json` 保存、静的 HTML/JS 配信、非公開バイナリ配信。サーバーは置き場であって正ではない（sha256 照合で改ざん無効化）。
- レポート内容: ホスト名・ロール・Tailnet（自分 / lending）・適用 SHA・winget list・失敗項目・再起動待ち・最終実行日時。
- HTML はブラウザ側で reports と GitHub 上の hosts.json・パッケージ JSON を突き合わせ、ズレ・適用 SHA・未報告PCを表示。**閲覧専用**。閲覧は自分の Tailnet の端末から。

### 導入（USB 1本、既存 Windows を利用）
- 人の操作は3つ: ①OOBE で管理用ローカル管理者を作成 ②USB の `Setup.cmd` をダブルクリック→UAC ③hosts.json の未使用ホスト名を番号で選択。以降自動（ホスト名変更・Tailscale・WAU・タスク登録・初回適用）。USB AutoRun は不可。
- Tailscale 参加: ホスト名のロールで分岐。private は自分の Tailnet にブラウザログイン（`tailscale up`）。remote / lending は Auth Key（`bws` に登録した `TAILSCALE_AUTHKEY_REMOTE` / `TAILSCALE_AUTHKEY_LENDING` を環境変数 → `LocalStore` → 画面入力の順で取得、キーは Git に置かない）で `tailscale up --unattended --auth-key=file:...` による無人参加。

### lending 固有
- マシン段が固定名の標準ローカルユーザーを1つ作成（パスワードは貸出ごとに管理者が設定）。
- 返却時に端末上で `Start-Setup.ps1 -ResetLending`: ユーザーとプロファイルを削除→再作成。
- 管理用ローカル管理者は非開示（端末ごとに別パスワード、Windows LAPS 検討）。

## 実装順（private 1台＝検証用PCで動かしてから広げる）
1. 定義の移行: パッケージ一覧の JSON 化、`fleet/hosts.json`、Install-Apps.ps1 のロール対応（挙動は今と同じ）
2. 自動更新スクリプト: マシン段／ユーザー段への分割、タスク登録、ローカルログ、main/release 追従
3. 管理サーバー＋ダッシュボード（remote 機）
4. WAU 許可リスト、choco 自作パッケージのサーバー配信化
5. LGPO 層（base / remote / lending）
6. USB 導入（Setup.cmd・ホスト名選択・Tailnet ごとの参加方法）
7. lending 仕上げ: remote 機の lending Tailnet への共有と `autogroup:shared` 制限、lending Tailnet の ACL、利用者アカウントと -ResetLending

## 主に触るファイル
- `windows/Start-Setup.ps1`（-Update の中身差し替え、-ResetLending 追加）
- `windows/installer/Install-Apps.ps1`、`windows/installer/packages/*.ps1` → `fleet/packages/*.json`
- `windows/installer/packages/local/bartender/tools/chocolateyInstall.ps1`（`Resolve-BartenderAsset` をサーバー URL＋sha256 に）
- `windows/settings/Set-ServerMode.ps1`・`Set-WindowsSettings.ps1`（マシン段／LGPO との切り分け）
- 新規: `fleet/hosts.json`、`fleet/lgpo/*.txt`、自動更新スクリプト本体（`windows/updater/`）、管理サーバー、ダッシュボード HTML、USB 用 `Setup.cmd`
- Tailscale の ACL（2 Tailnet 分）は管理画面側。内容は docs に記録する

## 検証
- 各段階で `-DryRun` が使えることを維持し、検証用PC（main 追従）で実適用。
- フェーズ1: 移行前後で Install-Apps.ps1 -DryRun の出力（導入対象一覧）が一致すること。
- フェーズ2: タスクスケジューラから SYSTEM で実行→ログ確認、main に push→6時間以内（または手動トリガー）に適用 SHA が更新されること。
- フェーズ3: レポートが `reports/<host>.json` に届き、ダッシュボードでズレと未報告PCが表示されること。
- フェーズ4: sha256 を1文字変えたら非公開バイナリのインストールが拒否されること。
- フェーズ7: lending PC から remote 機の 443 には届き、22/3389 には届かないこと。共有越しのレポートが受信され whois 照合が効くこと。lending PC 同士で ping が通らないこと。-ResetLending 後に前利用者のデータが残らないこと。

## 決定の追記（フェーズ1・管理画面の試作）
- bartender は `fleet/packages/tags/bartender.json` 専用。Default（private）に `-IncludeLocalApps` を付けても入らない。必要な端末は hosts.json で bartender タグを付ける。
- `remote.json` は `private.json` と同じ内容。重複は許容する（dev タグへの集約はしない）。
- 管理画面（`fleet/dashboard/`）は、パッケージ一覧と hosts.json に加えて `fleet/roles.json`（ロールごとの権限の説明と `lgpoLayers`）と `fleet/lgpo/<layer>.txt`（`LGPO.exe /parse` 形式。各項目の前に gpedit のパスを `;` コメントで書き、注記は `;!`）を読む。今は `fleet/dashboard/sample/` のサンプルで動く。

## 決定の追記（フェーズ2・自動更新スクリプト）
- 本体は `windows/updater/`。手順と確認方法は [updater/README.md](updater/README.md)。
  - `Invoke-MachineUpdate.ps1`（マシン段）、`Invoke-UserUpdate.ps1`（ユーザー段）、`Register-Updater.ps1`（タスク登録・`-Unregister`）
  - 判断ロジック（適用要否・未登録判定・レポート組み立て・outbox）は `UpdaterCore.psm1` に分け、`windows/tests/` の Pester で確かめる。
- GitHub の参照先（所有者・リポジトリ名）は `UpdaterCore.psm1` の1か所。API は未認証で、1回の実行で使うのはブランチ SHA の取得1回だけ。
- 適用する条件は「ring の SHA が変わった」「hosts.json の role / ring / tags が変わった」「前回の全適用から24時間以上」のいずれか。
  hosts.json は main から読むので、release の端末では台帳の変更が ring の SHA に現れないため、台帳の変化も条件に入れた。
- `C:\ProgramData\PCManagement\` は継承を切り、SYSTEM・Administrators だけが書ける（Users は読み取りのみ）。
  既定の ProgramData の権限では標準ユーザーがファイルを置けて、それを SYSTEM が実行しうるため。
  このためユーザー段のログと状態は `%LOCALAPPDATA%\PCManagement\` に置く。
- タスクは `bin\` のコピーを起動し、マシン段が適用のたびに新しいコミットの版で置き換える（自動更新スクリプト自身も更新される）。
- 各スクリプト（Install-Apps.ps1 等）は子プロセスの PowerShell で動かす。手で実行したときと同じく、1つの文のエラーで全体が止まらない。
- `Start-Setup.ps1 -Update` は、登録済みならマシン段のタスクを「今すぐ実行」（`force-next-run` を置いて SHA に関係なく適用）し、
  終わるのを待ってユーザー段を本人の権限で流す。Setup-Wsl・Set-WindowsSettings・`-SyncSecrets` は段に入っていないので従来どおり続けて流す。
- フェーズ2では、`-Prune` 相当の自動削除と WAU・LGPO はまだ段に入れていない（フェーズ4・5）。

## 決定の追記（エイリアスの JSON 化）
- エイリアスもパッケージと同じく `fleet/aliases/{base,private,remote,lending}.json` ＋ `tags/<tag>.json` で持ち、base → ロール → tags の順に合成する。
  キーは `alias`（`Set-Alias`）・`url`（関数）・`snippets`（`windows/settings/profile/<name>.ps1` をそのまま連結）。
  alias と url は名前が同じなら後の層が勝つ。snippets は重複を除いた和集合で、最初に出た順を保つ。タグのファイルは無くてよい。
  `remote.json` は `private.json` と同じ内容を重複して持つ。管理画面の「インストールするアプリ」タブにも一覧を出す。
- `Set-Aliases.ps1` は本人の `$PROFILE` だけを書くので昇格しない。ユーザー段（`Invoke-UserUpdate.ps1`）は管理者かどうかに関係なく、
  role / tags / DryRun を渡して全ユーザーで流す（以前は管理者のときだけで、昇格すると別の管理者の `$PROFILE` に書かれる恐れがあった）。
- url は `Start-Process 'url'` で既定のブラウザで開く（以前は `& chrome 'url'`）。旧 Default / Clinic の出力との差はこれだけ。
- スニペットは役割ごとに分けた: `session`・`vault`（SecretStore → 環境変数）・`setup` は base、`apikeys`（Sync-ApiKeys）・`dev`・`server`・`power` は private / remote、
  `canfield`（vectraDb）は private / remote / lending。`Sync-ApiKeys` は旧 Clinic に無かったため base から外した。
- `Start-Setup.ps1 -Aliases` は、マシン段が適用したロール（`state.json` の role / tags）に従う。`state.json` が無ければ `install-profile.txt`、
  `-Clinic` を付けたときは従来どおり lending ＋ bartender。`-ProfileType`（Default → private、Clinic → lending ＋ bartender）は互換用に残す。
- lending はユーザー段が無いので、エイリアスは `Start-Setup.ps1 -Clinic` / `-Aliases` を手で流したときだけ入る。

## 決定の追記（初回セットアップを自動更新スクリプトで行う）
- 新しい PC の初回セットアップは Start-Setup.ps1 ではなく `Register-Updater.ps1 -RunNow` で行う。
  登録したあと、マシン段のタスクを `force-next-run` 付きで今すぐ動かして終わるまで待ち、続けてユーザー段をその人の権限で流す。
  初回と2回目以降で同じ経路を通るので、入る中身がずれない。`Start-Setup.ps1 -Update`（登録済みのとき）も中でこれを呼ぶ。
- ユーザー段はログオンの1分後に動くため、新しい PC ではマシン段がまだ終わっておらず何もせずに終わる。`-RunNow` が続けて流すのはこのため。
- 段に足したもの:
  - マシン段: `Set-WindowsSettings.ps1 -Part Machine`（Windows の機能の有効化、全ロール）。remote の `Set-ServerMode.ps1` は、sshd が無ければ `Add-WindowsCapability` で入れる。
  - ユーザー段: そのユーザーの初回（`user-state.json` が無いとき）だけ `Set-WindowsSettings.ps1 -Part User`（デスクトップとタスクバーの整理、Docker の WSL 連携）と `Set-Workspace.ps1`。
    タスクバーの整理はピン留めを消して explorer を再起動するので、毎回は流さない。
  - ユーザー段で失敗した段があれば `user-state.json` の appliedSha を空で保存し、次のログオンでもう一度すべて流す（24時間待たない）。
- 段に入れず手で1回だけ行うもの: 再起動、`Setup-Wsl.ps1`（Ubuntu の初回起動でユーザー作成を対話で求められる）、`tailscale up`（ブラウザでのログイン）、`-SyncSecrets`（bws のトークンを手で渡す）。
- Start-Setup.ps1 の初回経路（`-Update` なし）は、台帳に載せない PC 向けに残す。
- `Clear-DesktopTaskbar.ps1` は自己昇格をやめた（ユーザー段で UAC を出さないため。昇格すると別アカウントの HKCU を書く恐れもある）。管理者でないときは公開デスクトップ（`C:\Users\Public\Desktop`）だけ飛ばす。

## 決定の追記（Setup.cmd とセットアップの画面）
- 初回セットアップと手動の更新の入口を、リポジトリ直下の `Setup.cmd`（ダブルクリック → UAC）で開く画面（`windows/ui/Show-SetupWindow.ps1`、WinForms）にした。
  コマンドの打ち間違い（存在しないオプションは無視されて別の動きになる）と、「動いているのか弾かれたのか」が分からない問題を避けるため。
- 画面は入口と表示だけで、処理は既存のスクリプト（`Register-Updater.ps1 -RunNow`、`Invoke-MachineUpdate.ps1 -DryRun`、`Setup-Wsl.ps1`、`tailscale up` など）を子プロセスで呼ぶ。
  子の出力は一時ファイルに書かせ、1秒ごとのタイマーで読む（PS 5.1 で別スレッドのイベントを扱わないため）。「2」の実行中は、マシン段のログも同じ欄に流す。
- 状態の行（台帳・適用済み・タスク・実行中か）は `UpdaterCore.psm1` の `Get-SetupStatus` で組み立て、Pester で確かめる。
  実行中の判定は、タスクの State に加えて `update.lock` が開けないこと（手で始めたマシン段も拾う）。実行中は「最新にする」と「2」を止める。
- HTML ファイルは、ブラウザの安全制限で PowerShell を起動できないので採らなかった。HTA（mshta）は古い仕組みで、Defender などに止められることがあるので採らなかった。
- 画面は GitHub を見ない（開くたびに API を使わないため）。「最新にする」で手元のコピーを更新してから「1. 確認」を押す。
- フェーズ6のうち、ホスト名の選択と USB からの導入はまだ。`Setup.cmd` はその入口にもなる。

## 決定の追記（既にある別のものを消して入れ直す）
- 画面に「既存を消して入れ直す」と「台帳にないアプリ」を足した。破壊的な処理はどちらも、対象を一覧にした確認ダイアログ（DryRun も選べる）と、もう一度の Yes/No のあとにだけ走る。
  実行は `windows/updater/Remove-OldSetup.ps1`（子プロセス）。何を消すかの判定は `UpdaterCore.psm1` の純粋関数（`Get-OldSetupPlan`・`Get-PackageConflicts`・`Get-UnmanagedPackages`）に置き、Pester（`tests/ReplaceSetup.Tests.ps1`）で確かめる。
- 1. このセットアップ一式の以前の版（`Get-OldSetupPlan`）。消すのは、このセットアップが自分で作る決まった場所だけ（ディスク全体からクローンを探すことはしない）。
  - `\PCManagement\` のタスクは全部消す（MachineUpdate / UserUpdate は直後の `Register-Updater.ps1 -RunNow` がこのフォルダの版で登録し直す）。ただし `FleetServer` は、このフォルダの `fleet/server.json` の host の PC では残す（適用のたびにマシン段が最新にする。止めるとダッシュボードが落ちる）。
  - `bin\` は今の版のファイル名（updater の4つ、server host なら server の3つと `www\`）以外を消す。今の版のファイルは消さずに上書きする。
  - `repo\` は state.json の appliedSha のスナップショットだけ残す（ユーザー段と管理サーバーがそこから動く。強制の適用が新しいものを落とすまでの間に壊れないように）。`tmp\`・`winget-export.json` は途中で止まった実行の残りなので消す。
  - 残す: `logs\`・`outbox\`（未送信のレポート）・`server\`（受け取ったレポート）・`config.json`（手で決めた送り先）・`state.json`（ロール。lending の判定に使い、強制の適用で書き直される）・`update.lock`・`force-next-run`、ユーザー段の `%LOCALAPPDATA%\PCManagement\`。
    `user-state.json` を消すとユーザー段の初回処理（デスクトップのショートカット全削除など）がもう一度走るので残す。
  - 旧来の Start-Setup.ps1 の残りは、コードにある `%LOCALAPPDATA%\MyInitSetting\install-profile.txt`・`installed-manifest.json`（空になればフォルダも）と、iex 実行が落とす `%TEMP%\My_init_setting\`・`.zip`。
    旧来の方式はタスクを作らないので、消すタスクは無い。いま動いているコピー（Setup.cmd のフォルダ）とそれを含むフォルダは消さない。
  - マシン段の実行中（`update.lock` が開けない）は何も消さない。
  - 入れ直すのは `Register-Updater.ps1 -RunNow` なので、アプリと設定は（これまでどおり）台帳の ring のコミットが入る。このフォルダの版になるのは bin\ とタスクの登録で、マシン段が適用のたびに ring の版で置き換える。
- 2. 台帳のアプリの別の入れ方（`Get-PackageConflicts`）。表示名やあいまいな一致では判定しない。`fleet/packages/equivalents.json` に「同じアプリの別の入れ方」を ID で並べ、在庫（winget export・choco list・npm ls -g・uv tool list・cargo install --list）と完全一致（大文字小文字は無視）したものだけを対象にする。
  - choco / npm / uv / cargo は自分で入れたものを記録しているので、そこで見つかれば対象にする。winget は choco や手動のインストーラーが入れたものも「アプリと機能」から同じ ID で出すため、winget だけで見つかったものは、台帳の方法で見えていないときだけ対象にする（見えているときは同じものの可能性があり「触らないもの」に出す）。同じマネージャーの別 ID（choco の本体と `.install`）も同じ扱い。
  - 台帳自身に載っている ID は対象にしない。Store（msstore）の ID も表に書ける。winget の machine / user スコープの違いは在庫から分からないので見ない。
  - 一覧は最初からチェック済みで、外せる。アンインストールは各マネージャーの通常の uninstall（`winget uninstall -e --id --silent`、`choco uninstall -y`、`npm uninstall -g`、`uv tool uninstall`、`cargo uninstall`）。
- 3. 台帳にないアプリ（`Get-UnmanagedPackages`）。Windows の「アプリと機能」全部は数百件になり、ドライバーやランタイムも混じるので出さない。範囲はパッケージマネージャーが ID で把握しているもの（winget の winget ソース・choco・npm -g・uv tool・cargo）に限る。
  ただし winget の在庫は winget が入れたものに限らない（ID が付けばほかの方法で入れたものも出る）。そのため一覧は最初どれもチェックせず、チェックしたものだけ消す。
  出さないもの: 台帳のアプリとその equivalents、台帳の choco パッケージの `.install` / `.portable`、msstore ソース（標準・OEM の Store アプリ）、ランタイムと Windows の部品（VC++・VCLibs・UI.Xaml・.NET・WindowsAppRuntime・Edge / WebView2・App Installer・OneDrive・Windows Terminal・Visual Studio）、パッケージマネージャー本体（chocolatey・npm・corepack）、choco の依存（KB*・vcredist*・dotnet*・netfx*）、このセットアップが台帳の外で入れるもの（Office・WSL・Ubuntu）。

## 決定の追記（Orca を全 PC に入れる）
- Orca（`StablyAI.Orca`）は electron-builder の one-click・ユーザー単位のインストーラーで、`%LOCALAPPDATA%\Programs\orca` に入る。全ユーザー向け（`/allusers`）には入れられない。
- そのため SYSTEM のマシン段では入れず、パッケージ一覧に `wingetUser` キーを足して、ユーザー段が `winget install --scope user` で入れる。`base.json` に置くので、private / remote のどのユーザーにも入る。
- lending はユーザー段が無いので入らない（入れるなら、lending にユーザー段を足すか、利用者が自分で入れる）。
- マシン段のレポート（SYSTEM の winget）には本人のアプリが出ないため、ダッシュボードは `wingetUser` の導入済みを照合しない（npm 等と同じ扱い）。

## 決定の追記（フェーズ3・管理サーバー）
- サーバー機は `fleet/server.json`（`{ "host": "WSB3-REMOTE", "port": 8081 }`）で指定する。hosts.json の形は変えていない。各 PC は main から読む。
- 本体は `windows/fleet-server/`。`FleetServerCore.psm1`（検証・ルーティング・設定。Pester 対象）、`Start-FleetServer.ps1`（HttpListener）、`Register-FleetServer.ps1`（タスク `\PCManagement\FleetServer`。`tailscale serve` は設定しない）。
  server.json の host のマシン段が、適用のたびでなく実行のたびに `Register-FleetServer.ps1` を呼び、bin と www を最新にする。
- API（`http://localhost:<port>/`、外へは fileserve の proxy.py 経由。ダッシュボードは `https://<host>/fleet/`、レポートは `https://<host>/api/...` のまま）:
  - `GET /` ダッシュボード（`<!doctype html>` を付けて返す）、`GET /config.json`（GitHub raw の fleetBase・branchesApi・`reportsUrl: "api/reports"`・staleHours）
  - `GET /api/reports` → `{ generatedAt, reports: [...] }`、`POST /api/report` → レポート 1 件（上限 1 MB）。host 名は `^[A-Za-z0-9-]{1,63}$`、appliedSha は 40 桁 hex か空。台帳に無い host も保存する（画面が「台帳に未登録」と出す）。
  - 保存先は `C:\ProgramData\PCManagement\server\reports\<host>.json`（Git の外）。ログは `logs\fleet-server-YYYYMMDD.log`。
- 送り先は `https://<host小文字>.<MagicDNS 接尾辞>/api/report`。`config.json` の `reportUrl` があればそれを優先する。送れなかったレポートは outbox に溜め、次のマシン段が古い順に再送する。
- 前提: 送り先の `<host小文字>.<MagicDNS 接尾辞>` は、サーバー機の Tailscale のノード名が Windows のホスト名と同じであることを前提にする（改名や重複で `-1` が付くと届かない。そのときは config.json の `reportUrl` で固定する）。
- 手動手順（1回だけ）: tailnet の管理画面（Admin console > DNS）で MagicDNS と HTTPS 証明書を有効にする。（`tailscale serve` は workspace の fileserve が設定する。fileserve/README.md）
- まだ入れていないもの: 送信元の認証（`tailscale whois` 照合。フェーズ7）、lending の tailnet 越しの送信。`fleet/roles.json`・`fleet/lgpo/` が無いので、画面はその部分を「見つからない」と表示する。
