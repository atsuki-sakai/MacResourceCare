# Mac Resource Care

CPU使用率と空きメモリをメニューバーに表示し、設定した条件が続くと、Claude CodeまたはCodex CLIで候補を審査して掃除するmacOSアプリです。SwiftとAppKit、SwiftUIで実装しています。

## 使い始める

[Apple Silicon版のダウンロード（GitHub Releases）](https://github.com/atsuki-sakai/MacResourceCare/releases/latest)

1. リリースページの「Assets」から `MacResourceCare-arm64.zip` をダウンロードして展開し、「Mac Resource Care.app」を開きます。初回は設定画面が開きます。必要ならアプリケーションフォルダへ移して使えます。配布版はアドホック署名で、Appleの公証は未取得です。
2. メニューバーの波形アイコンをクリックし、「掃除候補を確認」を選びます。候補の検索はローカルで動きます。
3. 設定の「AIによる審査」で、ログイン済みのCLIを選びます。Codexはターミナルで `codex login` を実行してChatGPTでログインします。Claudeは `claude auth login` でClaudeの契約アカウントにログインします。審査では選んだサービスの利用枠を使います。利用上限を超えたときの追加利用はアカウント側の設定に従います。[Codexの認証](https://developers.openai.com/codex/auth/)・[Claudeのサブスクリプションと非対話利用](https://support.claude.com/en/articles/15036540-use-the-claude-agent-sdk-with-your-claude-plan)
4. 手動で試す場合は「掃除候補」で項目を選び、「AIで審査して掃除…」を押します。処理結果は「履歴」に残ります。
5. 自動化するには「設定」で開始条件・保管日数・対象を選び、「閾値に達したら自動で掃除」をオンにします。ウインドウを閉じても監視は続きます。終了はメニューバーから操作します。

## 初期設定と計測値

| 項目 | 初期値 |
| --- | --- |
| 自動掃除 | オフ |
| AI | Codex CLI |
| CPU使用率 | 90%以上 |
| 空きメモリ | 1 GiB以下 |
| 空きディスク | 条件はオフ。オンにすると初期値は10 GiB以下 |
| 対象期間 | 30日以上 |
| 掃除対象 | Homebrew、Xcode |
| 一度に審査する候補 | 最大12件 |

測定間隔は約5秒です。有効な指標のうち、同じ指標が約30秒続けて閾値に達すると自動検索を開始します。再度実行するには、監視中に有効な指標すべてが一度正常に戻り、前回の自動実行から30分以上たつ必要があります。前回の実行時刻は終了後も保存します。

CPUはマシン全体のCPU時間の差分です。最初の計測は比較元がないため「—」を表示します。空きメモリはmacOSが報告する空きページ数にページサイズを掛けた値です。空きディスクはホームフォルダがあるボリュームを計測します。CPUとメモリは掃除を始める合図で、ファイルの掃除によって回収できるのはディスク領域です。

## 掃除の範囲と復元

| 種類 | 候補にするもの | 復元方法 |
| --- | --- | --- |
| Homebrew | 標準のダウンロードキャッシュにある、完成済みのbottleアーカイブ。アクセス日と更新日が保管期間を超えたもの | Finderのゴミ箱から戻すか、Homebrewで再取得 |
| Xcode | 標準のDerivedData内のModuleCache.noindexにある古いClangモジュール（.pcm） | Finderのゴミ箱から戻すか、次のビルドで再生成 |
| Docker Desktop | ローカルの標準ソケットで検出した、古く、使用中でも共有中でもない通常のビルドキャッシュ | 元のDockerfile、ビルドコンテキスト、依存先を使って再ビルド。これらが揃っている場合に有効にしてください |
| ローカルDB | 選択フォルダの直下にある既知の形式の静的ダンプ（.sql、.dump、.backup）。内容が一致する複製のうち古いもの | 同じ内容のダンプを少なくとも1部保持。移動した複製もゴミ箱から復元可能 |

ファイルをゴミ箱に移した直後は、ディスクの空き容量はほぼ変わりません。容量を回収するには、Finderのゴミ箱で該当する項目を選んで削除します。Dockerは対象のキャッシュをデーモン側で削除します。コンテナ、イメージの一括削除、ボリューム、稼働中のDB、SQLite本体、プロジェクトのソースは対象外です。

## AI連携と履歴

アプリが候補の種類・容量（MiB単位）・今回の審査でだけ使うIDをCLIに渡します。CLIにファイル内容や候補のパスを渡す処理はありません。AIの返答は承認するIDの一覧に制限しています。アプリが応答の形式とIDを検証し、実行直前に各候補の状態を再確認します。ログインが確認できない場合や応答を検証できない場合は、その回の掃除を中止します。

CLIは `~/.local/bin`、`/opt/homebrew/bin`、`/usr/local/bin`、Codex.appの同梱バイナリから探します。非対話実行とツール制限のオプションに対応するバージョンが必要です。このMacで確認したCLIはCodex 0.169.0とClaude Code 2.1.332です。[Codexの非対話実行](https://developers.openai.com/codex/noninteractive/)・[Claude Code CLIリファレンス](https://code.claude.com/docs/en/cli-reference)

設定・直近100件の履歴・自動実行の最終時刻は、アプリ用のmacOS設定領域に保存します。履歴のファイル名と、選択したダンプフォルダのパスはローカルに保管されます。

## ソースからビルド

macOS 13以降を対象にしています。同梱の実行ファイルはApple Silicon用です。ソースのディレクトリで次のコマンドを実行すると、使用中のMac向けにビルドできます。Swift 5.9以降とmacOS SDKのあるXcodeまたはCommand Line Toolsが必要です。

```sh
swift test
./Scripts/build-app.sh
open "dist/Mac Resource Care.app"
```

ローカル用にアドホック署名します。配布用のDeveloper ID署名とAppleの公証は行っていません。
